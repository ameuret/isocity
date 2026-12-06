# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "socket"
require "tmpdir"
require "uri"

RSpec.describe Isocity::BuildingsToSvg do
  # Bbox chosen so the equirectangular projection has clean numbers:
  # center latitude 0 => kx = 1, scale = 1200 / 0.004 = 300000, height = 1800.
  let(:bbox) { described_class::Bbox.new(0.003, 2.0, -0.003, 2.004) }
  let(:tool) { described_class.new(bbox: bbox) }
  let(:fixture) { File.read(File.expand_path("fixtures/overpass_sample.json", __dir__)) }
  let(:buildings) { tool.parse_overpass(fixture) }
  let(:cache_dir) { Dir.mktmpdir("isocity-cache") }

  # Serves one canned HTTP response on a local TCP socket and returns the
  # URL plus a thread yielding the captured request line and body.
  def stub_overpass(body, code: "200")
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      sock = server.accept
      request_line = sock.gets
      length = 0
      while (line = sock.gets) && line != "\r\n"
        key, value = line.chomp.split(":", 2)
        length = value.to_i if key.to_s.downcase == "content-length"
      end
      payload = sock.read(length)
      reason = "Internal Server Error"
      reason = "OK" if code == "200"
      head = "HTTP/1.1 #{code} #{reason}\r\nContent-Type: application/json\r\n" \
        "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n"
      sock.write(head + body)
      sock.close
      server.close
      [request_line, payload]
    end
    ["http://127.0.0.1:#{server.addr[1]}/api/interpreter", thread]
  end

  describe ".parse_args" do
    it "accepts a valid bbox and applies defaults" do
      options = described_class.parse_args(%w[0.003 2.0 -0.003 2.004])
      expect(options[:coords]).to eq([0.003, 2.0, -0.003, 2.004])
      expect(options[:url]).to eq(described_class::DEFAULT_URL)
      expect(options[:timeout]).to eq(described_class::DEFAULT_TIMEOUT)
      expect(options[:width]).to eq(described_class::DEFAULT_WIDTH)
    end

    it "accepts a negative leading coordinate (southern hemisphere)" do
      options = described_class.parse_args(%w[-t 30 -33.8 151.1 -33.9 151.3])
      expect(options[:coords]).to eq([-33.8, 151.1, -33.9, 151.3])
      expect(options[:timeout]).to eq(30)
    end

    it "treats everything after -- as positional" do
      options = described_class.parse_args(["--", "-33.8", "151.1", "-33.9", "151.3"])
      expect(options[:coords]).to eq([-33.8, 151.1, -33.9, 151.3])
    end

    it "parses the location name with -n, --name and --name=" do
      args = ["--name", "Den En Chofu 5 chome", "0.003", "2.0", "-0.003", "2.004"]
      expect(described_class.parse_args(args)[:name]).to eq("Den En Chofu 5 chome")
      expect(described_class.parse_args(%w[-n Chofu 0.003 2.0 -0.003 2.004])[:name]).to eq("Chofu")
      expect(described_class.parse_args(%w[--name=Chofu 0.003 2.0 -0.003 2.004])[:name]).to eq("Chofu")
      expect(described_class.parse_args(%w[0.003 2.0 -0.003 2.004])[:name]).to be_nil
    end

    it "sets bypass_cache with -b or --bypass-cache" do
      expect(described_class.parse_args(%w[-b 0.003 2.0 -0.003 2.004])[:bypass_cache]).to be(true)
      expect(described_class.parse_args(%w[--bypass-cache 0.003 2.0 -0.003 2.004])[:bypass_cache]).to be(true)
      expect(described_class.parse_args(%w[0.003 2.0 -0.003 2.004])[:bypass_cache]).to be(false)
    end

    it "rejects the wrong number of arguments" do
      expect { described_class.parse_args(%w[1 2 3]) }
        .to raise_error(described_class::Error, /4 arguments/)
    end

    it "rejects non-numeric coordinates" do
      expect { described_class.parse_args(%w[a b c d]) }
        .to raise_error(described_class::Error, /invalid coordinate/)
    end

    it "rejects non-finite coordinates" do
      expect { described_class.parse_args(%w[NaN 2 -0.003 2.004]) }
        .to raise_error(described_class::Error, /coordinate/)
    end

    it "rejects north not above south" do
      expect { described_class.parse_args(%w[-0.003 2.0 0.003 2.004]) }
        .to raise_error(described_class::Error, /SOUTH < NORTH/)
    end

    it "rejects out-of-range latitudes" do
      expect { described_class.parse_args(%w[91 2 -90 3]) }
        .to raise_error(described_class::Error, /-90 <= SOUTH < NORTH <= 90/)
    end

    it "rejects east not right of west" do
      expect { described_class.parse_args(%w[0.003 2.004 -0.003 2.0]) }
        .to raise_error(described_class::Error, /WEST < EAST/)
    end
  end

  describe ".sanitize_name" do
    it "downcases and dash-separates while constraining to a-z 0-9" do
      expect(described_class.sanitize_name("Den En Chofu 5 chome")).to eq("den-en-chofu-5-chome")
      expect(described_class.sanitize_name("a--b  c")).to eq("a-b-c")
    end

    it "transliterates accents via NFKD + ASCII before filtering" do
      expect(described_class.sanitize_name("Hôtel de Ville!")).to eq("hotel-de-ville")
      expect(described_class.sanitize_name("Den En Chōfu 5-chōme")).to eq("den-en-chofu-5-chome")
      expect(described_class.sanitize_name("Ångström μ")).to eq("angstrom")
    end

    it "returns an empty string for nil or unsalvageable names" do
      expect(described_class.sanitize_name(nil)).to eq("")
      expect(described_class.sanitize_name("!!!")).to eq("")
    end

    it "caps the length at 64 characters without a trailing dash" do
      sanitized = described_class.sanitize_name("ab " * 40)
      expect(sanitized.length).to be <= 64
      expect(sanitized).not_to end_with("-")
      expect(described_class.sanitize_name("a" * 100).length).to eq(64)
    end
  end

  describe "#overpass_query" do
    it "targets buildings in the bbox with the configured timeout" do
      query = tool.overpass_query
      expect(query).to include("[out:json][timeout:60]")
      expect(query).to include('way["building"](-0.003,2.0,0.003,2.004)')
      expect(query).to include('relation["building"](-0.003,2.0,0.003,2.004)')
      expect(query).to include("out body;")
      expect(query).to include("out skel qt;")
    end
  end

  describe "#parse_overpass" do
    it "builds one building per closed way and per building relation" do
      expect(buildings.map(&:id)).to eq([100, 300])
    end

    it "uses the way nodes as the ring of a simple building" do
      expect(buildings[0].rings).to eq([
        [[0.0, 2.0], [0.0, 2.001], [0.001, 2.001], [0.001, 2.0], [0.0, 2.0]]
      ])
    end

    it "stitches relation outer ways into one ring and keeps the inner ring apart" do
      rings = buildings[1].rings
      expect(rings.size).to eq(2)
      expect(rings[0]).to eq([
        [0.0, 2.002], [0.0, 2.003], [0.001, 2.003], [0.001, 2.002], [0.0, 2.002]
      ])
      expect(rings[1]).to eq([
        [-0.001, 2.002], [-0.001, 2.003], [-0.0005, 2.0025], [-0.001, 2.002]
      ])
    end

    it "ignores open ways" do
      expect(buildings.map(&:id)).not_to include(400)
    end

    it "raises a clear error on non-JSON responses" do
      expect { tool.parse_overpass("<html>nope</html>") }
        .to raise_error(described_class::Error, /JSON/)
    end

    it "surfaces the remark field of error responses" do
      expect { tool.parse_overpass('{"remark":"line 1: parse error"}') }
        .to raise_error(described_class::Error, /parse error/)
    end
  end

  describe "#stitch_rings" do
    it "joins segments sharing an endpoint node" do
      expect(tool.stitch_rings([[7, 8, 5], [5, 6, 7]])).to eq([[7, 8, 5, 6, 7]])
    end

    it "reverses a segment when its tail matches" do
      expect(tool.stitch_rings([[5, 6, 7, 8], [5, 8]])).to eq([[5, 6, 7, 8, 5]])
    end

    it "drops segments that never close into a ring" do
      expect(tool.stitch_rings([[1, 2, 3]])).to eq([])
    end
  end

  describe "projection and SVG output" do
    it "maps the bbox corners to the viewBox corners" do
      expect(tool.project(-0.003, 2.0)).to eq([0.0, 1800.0])
      expect(tool.project(0.003, 2.004)).to eq([1200.0, 0.0])
    end

    it "renders one path per building with the evenodd fill rule" do
      svg = tool.svg_document(buildings)
      expect(svg).to include(
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1200 1800"'
      )
      expect(svg).to include('fill-rule="evenodd"')
      # 2 footprint paths + 2 minimum-area bounding rectangle paths.
      expect(svg.scan("<path ").size).to eq(4)
      expect(svg).to include('<path d="M 0,900 L 300,900 L 300,600 L 0,600 L 0,900 Z"/>')
      expect(svg).to include(
        "M 600,900 L 900,900 L 900,600 L 600,600 L 600,900 Z " \
        "M 600,1200 L 900,1200 L 750,1050 L 600,1200 Z"
      )
    end

    it "writes the SVG document to disk" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "out.svg")
        expect(tool.write_svg(path, buildings)).to eq(2)
        expect(File.read(path)).to include("<svg")
      end
    end
  end

  describe "#fetch_overpass" do
    it "POSTs the query as form data and parses the JSON response" do
      url, thread = stub_overpass(fixture)
      tool = described_class.new(bbox: bbox, url: url, cache_dir: cache_dir)
      buildings = tool.fetch_overpass
      request_line, payload = thread.value
      expect(request_line).to start_with("POST /api/interpreter ")
      data = URI.decode_www_form(payload).assoc("data")[1]
      expect(data).to include('way["building"](-0.003,2.0,0.003,2.004)')
      expect(buildings.map(&:id)).to eq([100, 300])
    end

    it "raises a clear error when the API answers with an error status" do
      url, thread = stub_overpass("boom", code: "500")
      tool = described_class.new(bbox: bbox, url: url, cache_dir: cache_dir)
      expect { tool.fetch_overpass }.to raise_error(described_class::Error, /HTTP 500/)
      thread.value
      expect(File.exist?(tool.cache_path)).to be(false)
    end

    it "wraps connection failures (httpx ErrorResponse) in a clear error" do
      tool = described_class.new(bbox: bbox, url: "http://127.0.0.1:1/api/interpreter",
        cache_dir: cache_dir)
      expect { tool.fetch_overpass }.to raise_error(described_class::Error, /failed/)
      expect(File.exist?(tool.cache_path)).to be(false)
    end
  end

  describe "response cache" do
    # A second canned response with only the simple way building (id 100).
    let(:other_fixture) do
      <<~JSON
        {"elements":[
          {"type":"node","id":1,"lat":0.0,"lon":2.0},
          {"type":"node","id":2,"lat":0.0,"lon":2.001},
          {"type":"node","id":3,"lat":0.001,"lon":2.001},
          {"type":"node","id":4,"lat":0.001,"lon":2.0},
          {"type":"way","id":100,"nodes":[1,2,3,4,1],"tags":{"building":"yes"}}
        ]}
      JSON
    end

    def seed_cache(body)
      tool = described_class.new(bbox: bbox, cache_dir: cache_dir)
      FileUtils.mkdir_p(cache_dir)
      File.write(tool.cache_path, body)
      tool
    end

    it "names the cache file with a SHA256 hash of the input coordinates" do
      tool = described_class.new(bbox: bbox, cache_dir: cache_dir)
      expected = Digest::SHA256.hexdigest(
        "#{described_class::CACHE_KEY_VERSION}:0.003,2.0,-0.003,2.004"
      )
      expect(File.basename(tool.cache_path)).to eq("#{expected}.json")
    end

    it "appends the sanitized name to the hash in the cache file name" do
      tool = described_class.new(bbox: bbox, cache_dir: cache_dir, name: "Den En Chofu 5 chome")
      expected = Digest::SHA256.hexdigest(
        "#{described_class::CACHE_KEY_VERSION}:0.003,2.0,-0.003,2.004"
      )
      expect(File.basename(tool.cache_path)).to eq("#{expected}-den-en-chofu-5-chome.json")
    end

    it "omits the name suffix when the name sanitizes to nothing" do
      tool = described_class.new(bbox: bbox, cache_dir: cache_dir, name: "!!!")
      expect(File.basename(tool.cache_path)).not_to include("-")
    end

    it "stores the coordinates and name under a top-level isocity key" do
      url, thread = stub_overpass(fixture)
      tool = described_class.new(bbox: bbox, url: url, cache_dir: cache_dir,
        name: "Den En Chofu 5 chome")
      tool.fetch_overpass
      thread.value
      # Must parse with a strict JSON parser (no magic comments).
      data = JSON.parse(File.read(tool.cache_path))
      expect(data["isocity"]["version"]).to eq(described_class::CACHE_KEY_VERSION)
      expect(data["isocity"]["bbox"]).to eq(
        {"north" => 0.003, "west" => 2.0, "south" => -0.003, "east" => 2.004}
      )
      expect(data["isocity"]["name"]).to eq("Den En Chofu 5 chome")
      expect(data["isocity"]["cached_at"]).to be_a(String)
      expect(data["elements"]).to eq(JSON.parse(fixture)["elements"])
    end

    it "neutralizes control characters in the stored name" do
      tool = described_class.new(bbox: bbox, cache_dir: cache_dir, name: "a\nb\r\nc")
      expect(tool.cache_metadata["name"]).to eq("a b c")
    end

    it "reads back the cache file without any network access" do
      url, thread = stub_overpass(fixture)
      described_class.new(bbox: bbox, url: url, cache_dir: cache_dir,
        name: "Den En Chofu 5 chome").fetch_overpass
      thread.value
      dead = described_class.new(bbox: bbox, url: "http://127.0.0.1:1/api/interpreter",
        cache_dir: cache_dir, name: "Den En Chofu 5 chome")
      expect(dead.fetch_overpass.map(&:id)).to eq([100, 300])
    end

    it "saves the cache when both the name and the body contain non-ASCII text" do
      utf8_body = fixture.sub('"building": "yes"',
        '"building": "yes", "name": "Hôtel de Ville"')
      url, thread = stub_overpass(utf8_body.b) # .b => ASCII-8BIT, like Net::HTTP
      tool = described_class.new(bbox: bbox, url: url, cache_dir: cache_dir,
        name: "Hôtel de Ville")
      expect { tool.fetch_overpass }.not_to raise_error
      thread.value
      expect(File.basename(tool.cache_path)).to include("-hotel-de-ville.json")
      data = JSON.parse(File.read(tool.cache_path, encoding: "UTF-8"))
      expect(data["isocity"]["name"]).to eq("Hôtel de Ville")
      expect(data["elements"]).to eq(JSON.parse(utf8_body)["elements"])
    end

    it "saves the response to the cache after a successful fetch" do
      url, thread = stub_overpass(fixture)
      tool = described_class.new(bbox: bbox, url: url, cache_dir: cache_dir)
      tool.fetch_overpass
      thread.value
      data = JSON.parse(File.read(tool.cache_path))
      expect(data["elements"]).to eq(JSON.parse(fixture)["elements"])
    end

    it "serves the cached response without any network access" do
      url, thread = stub_overpass(fixture)
      described_class.new(bbox: bbox, url: url, cache_dir: cache_dir).fetch_overpass
      thread.value
      dead = described_class.new(bbox: bbox, url: "http://127.0.0.1:1/api/interpreter",
        cache_dir: cache_dir)
      expect(dead.fetch_overpass.map(&:id)).to eq([100, 300])
    end

    it "uses the cache instead of the network when present" do
      seed_cache(fixture)
      dead = described_class.new(bbox: bbox, url: "http://127.0.0.1:1/api/interpreter",
        cache_dir: cache_dir)
      expect(dead.fetch_overpass.map(&:id)).to eq([100, 300])
    end

    it "ignores the cache when bypass_cache is set and refreshes it" do
      seed_cache(fixture)
      url, thread = stub_overpass(other_fixture)
      fresh = described_class.new(bbox: bbox, url: url, cache_dir: cache_dir, bypass_cache: true)
      expect(fresh.fetch_overpass.map(&:id)).to eq([100])
      thread.value
      data = JSON.parse(File.read(fresh.cache_path))
      expect(data["elements"]).to eq(JSON.parse(other_fixture)["elements"])
    end
  end

  describe "minimum area bounding rectangles" do
    def polygon_area(points)
      closed = points + [points.first]
      closed.each_cons(2).sum { |a, b| a[0] * b[1] - b[0] * a[1] }.abs / 2.0
    end

    it "computes the convex hull without interior points" do
      points = [[0, 0], [4, 0], [4, 3], [0, 3], [2, 1], [1, 1]]
      expect(tool.convex_hull(points).sort).to eq([[0, 0], [0, 3], [4, 0], [4, 3]])
    end

    it "returns nil for degenerate (collinear) point sets" do
      expect(tool.min_area_rect([[0, 0], [1, 1], [2, 2]])).to be_nil
    end

    it "recovers a rotated rectangle with the expected area" do
      angle = 30 * Math::PI / 180
      corners = [[-2, -0.5], [2, -0.5], [2, 0.5], [-2, 0.5]].map do |x, y|
        [(x * Math.cos(angle) - y * Math.sin(angle)).round(6),
          (x * Math.sin(angle) + y * Math.cos(angle)).round(6)]
      end
      rect = tool.min_area_rect(corners)
      expect(rect.size).to eq(4)
      expect(polygon_area(rect)).to be_within(0.001).of(4.0)
    end

    it "finds the axis-aligned minimum for an L-shaped polygon" do
      points = [[0, 0], [4, 0], [4, 1], [1, 1], [1, 3], [0, 3]]
      rect = tool.min_area_rect(points)
      expect(polygon_area(rect)).to be_within(0.001).of(12.0)
    end

    it "plots one hull path per building in a separate dashed group" do
      svg = tool.svg_document(buildings)
      expect(svg).to include('stroke-dasharray="6 4"')
      # 2 footprint paths + 2 hull paths.
      expect(svg.scan("<path ").size).to eq(4)
      # Building 100 is an axis-aligned square, so its hull is the same square.
      expect(svg).to include('<path d="M 0,600 L 300,600 L 300,900 L 0,900 Z"/>')
    end
  end

  describe "--cache input mode" do
    it "accepts -c/--cache FILE without coordinates" do
      expect(described_class.parse_args(%w[--cache foo.json])[:cache]).to eq("foo.json")
      expect(described_class.parse_args(%w[-c foo.json])[:cache]).to eq("foo.json")
      expect(described_class.parse_args(%w[--cache=foo.json])[:cache]).to eq("foo.json")
      expect(described_class.parse_args(%w[--cache foo.json])[:coords]).to be_nil
    end

    it "rejects coordinates combined with --cache" do
      expect { described_class.parse_args(%w[--cache foo.json 1 2 3 4]) }
        .to raise_error(described_class::Error, /--cache/)
    end

    it "still requires 4 coordinates without --cache" do
      expect { described_class.parse_args(%w[1 2 3]) }
        .to raise_error(described_class::Error, /4 arguments/)
    end

    describe ".from_cache_file" do
      def write_cache(dir, with_meta: true)
        data = JSON.parse(fixture)
        if with_meta
          data["isocity"] = {
            "version" => described_class::CACHE_KEY_VERSION,
            "bbox" => {"north" => 0.003, "west" => 2.0, "south" => -0.003, "east" => 2.004},
            "name" => "Den En Chofu 5 chome",
            "cached_at" => "2026-12-06T10:00:00Z"
          }
        end
        path = File.join(dir, "cached.json")
        File.write(path, JSON.pretty_generate(data))
        path
      end

      it "builds a tool from the bbox stored in the cache metadata" do
        Dir.mktmpdir do |dir|
          path = write_cache(dir)
          tool = described_class.from_cache_file(path, url: "http://127.0.0.1:1/api/interpreter")
          expect(tool.bbox).to eq(described_class::Bbox.new(0.003, 2.0, -0.003, 2.004))
          expect(tool.name).to eq("Den En Chofu 5 chome")
          expect(tool.fetch_overpass.map(&:id)).to eq([100, 300])
        end
      end

      it "renders the SVG without any network access" do
        Dir.mktmpdir do |dir|
          path = write_cache(dir)
          tool = described_class.from_cache_file(path, url: "http://127.0.0.1:1/api/interpreter")
          out = File.join(dir, "out.svg")
          expect(tool.run(out)).to eq(2)
          expect(File.read(out)).to include("<svg")
        end
      end

      it "raises a clear error when the file has no isocity metadata" do
        Dir.mktmpdir do |dir|
          path = write_cache(dir, with_meta: false)
          expect { described_class.from_cache_file(path) }
            .to raise_error(described_class::Error, /metadata/)
        end
      end

      it "lets an explicit name: override the metadata name" do
        Dir.mktmpdir do |dir|
          path = write_cache(dir)
          expect(described_class.from_cache_file(path).name).to eq("Den En Chofu 5 chome")
          expect(described_class.from_cache_file(path, name: "New Name").name).to eq("New Name")
        end
      end

      it "honors --name in --cache mode for the default output file name" do
        Dir.mktmpdir do |dir|
          write_cache(dir)
          Dir.chdir(dir) do
            described_class.main(["--cache", "cached.json", "-n", "Hôtel de Ville!"])
          end
          expect(File.exist?(File.join(dir, "hotel-de-ville.svg"))).to be(true)
        end
      end

      it "falls back to the cache file name when --name is not given" do
        Dir.mktmpdir do |dir|
          write_cache(dir)
          Dir.chdir(dir) do
            described_class.main(["--cache", "cached.json"])
          end
          expect(File.exist?(File.join(dir, "cached.svg"))).to be(true)
        end
      end

      it "raises a clear error for a missing or invalid file" do
        expect { described_class.from_cache_file("/nonexistent/x.json") }
          .to raise_error(described_class::Error, /cache file/)
        Dir.mktmpdir do |dir|
          path = File.join(dir, "bad.json")
          File.write(path, "not json")
          expect { described_class.from_cache_file(path) }
            .to raise_error(described_class::Error, /JSON/)
        end
      end
    end
  end
end
