#!/usr/bin/env ruby
# frozen_string_literal: true

# Queries the Overpass API for the buildings inside a bounding box and writes
# an SVG file plotting their footprint polygons.
#
# Usage:
#   isocity [options] NORTH WEST SOUTH EAST
#
# Example:
#   isocity -o footprint.svg 48.8610 2.3400 48.8590 2.3450

require "digest"
require "fileutils"
require "httpx"
require "json"
require "optparse"
require "time"

require_relative "version"

module Isocity
  class BuildingsToSvg
    DEFAULT_URL = "https://overpass-api.de/api/interpreter"
    DEFAULT_TIMEOUT = 60
    DEFAULT_WIDTH = 1200
    DEFAULT_CACHE_DIR = File.join(ENV.fetch("XDG_CACHE_HOME") { File.join(Dir.home, ".cache") },
      "isocity")
    USER_AGENT = "isocity/#{Isocity::VERSION}"
    # Mixed into the cache key so a change of cache format invalidates old files.
    CACHE_KEY_VERSION = "buildings-v2"

    class Error < StandardError; end

    Bbox = Struct.new(:north, :west, :south, :east) do
      def to_s
        "#{north}_#{west}_#{south}_#{east}"
      end
    end

    # One building footprint: one or more rings of [lat, lon] coordinates.
    # The first ring is the outer outline, any further rings are holes.
    Building = Struct.new(:id, :rings)

    attr_reader :bbox, :url, :query_timeout, :width, :cache_dir, :bypass_cache, :name

    def initialize(bbox:, url: DEFAULT_URL, query_timeout: DEFAULT_TIMEOUT, width: DEFAULT_WIDTH,
      cache_dir: DEFAULT_CACHE_DIR, bypass_cache: false, name: nil)
      raise Error, "query timeout must be positive" unless query_timeout.to_i > 0
      raise Error, "width must be positive" unless width.to_i > 0

      @bbox = bbox
      @url = url
      @query_timeout = query_timeout.to_i
      @width = width.to_i
      @cache_dir = cache_dir
      @bypass_cache = bypass_cache
      @name = name
    end

    # Transliterates accents (NFKD + ASCII), downcases and constrains the name
    # to a-z 0-9 with dash separators, e.g. "Den En Chofu 5 chome" =>
    # "den-en-chofu-5-chome", "Hôtel de Ville!" => "hotel-de-ville".
    def self.sanitize_name(name)
      ascii = name.to_s.unicode_normalize(:nfkd).encode("ASCII", replace: "")
      sanitized = ascii.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
      sanitized[0, 64].gsub(/-+\z/, "")
    end

    def self.parse_args(argv)
      options = {
        output: nil, url: DEFAULT_URL, timeout: DEFAULT_TIMEOUT, width: DEFAULT_WIDTH,
        bypass_cache: false, name: nil, coords: nil
      }
      parser = OptionParser.new do |o|
        o.banner = "Usage: #{$PROGRAM_NAME} [options] NORTH WEST SOUTH EAST"
        o.separator ""
        o.separator "Plots OpenStreetMap building footprints (via the Overpass API) inside"
        o.separator "the rectangle NORTH WEST SOUTH EAST (decimal degrees) as an SVG file."
        o.separator ""
        o.separator "Options:"
        o.on("-o", "--output FILE",
          "SVG output file (default: buildings_<N>_<W>_<S>_<E>.svg)") { |v| options[:output] = v }
        o.on("-u", "--url URL",
          "Overpass interpreter URL (default: #{DEFAULT_URL})") { |v| options[:url] = v }
        o.on("-t", "--timeout SECONDS", Integer,
          "Overpass query timeout (default: #{DEFAULT_TIMEOUT})") { |v| options[:timeout] = v }
        o.on("-w", "--width PIXELS", Integer,
          "SVG width in pixels (default: #{DEFAULT_WIDTH})") { |v| options[:width] = v }
        o.on("-n", "--name NAME",
          "Location name: stored as a comment in the cache file and appended to its file name") do |v|
          options[:name] = v
        end
        o.on("-b", "--bypass-cache",
          "Ignore the cached Overpass response and query the API again") do
          options[:bypass_cache] = true
        end
        o.on("-h", "--help", "Show this help") do
          puts o
          exit
        end
      end
      rest = split_args(argv, parser)
      if rest.size != 4
        raise Error, "expected exactly 4 arguments: NORTH WEST SOUTH EAST\n\n#{parser}"
      end
      coords = rest.map { |arg| parse_coordinate(arg) }
      north, west, south, east = coords
      unless south >= -90 && north <= 90 && south < north
        raise Error, "need -90 <= SOUTH < NORTH <= 90, got SOUTH=#{south} NORTH=#{north}"
      end
      unless west >= -180 && east <= 180 && west < east
        raise Error, "need -180 <= WEST < EAST <= 180, got WEST=#{west} EAST=#{east}"
      end
      options[:coords] = coords
      options
    end

    VALUE_OPTIONS = %w[-o --output -u --url -t --timeout -w --width -n --name].freeze

    # Splits argv into option tokens (parsed by OptionParser) and positional
    # arguments. A token that parses as a number is always positional, so
    # negative coordinates (e.g. a southern NORTH) are not mistaken for flags.
    # Options must come before the coordinates; "--" also ends option parsing.
    def self.split_args(argv, parser)
      positional = []
      option_tokens = []
      tokens = argv.dup
      until tokens.empty?
        token = tokens.shift
        if token == "--"
          positional.concat(tokens)
          break
        elsif token.start_with?("-") && token != "-" && !numeric_token?(token)
          option_tokens << token
          base = token.split("=", 2).first
          if VALUE_OPTIONS.include?(base) && !token.include?("=")
            raise Error, "missing value for option #{base}" if tokens.empty?

            option_tokens << tokens.shift
          end
        else
          positional << token
          positional.concat(tokens)
          break
        end
      end
      parser.parse!(option_tokens)
      positional
    end

    def self.numeric_token?(token)
      Float(token)
      true
    rescue ArgumentError, TypeError
      false
    end

    def self.parse_coordinate(arg)
      value = Float(arg)
      raise Error, "coordinate must be a finite number, got #{arg.inspect}" unless value.finite?

      value
    rescue ArgumentError, TypeError
      raise Error, "invalid coordinate #{arg.inspect}: expected a number"
    end

    def overpass_query
      box = "#{bbox.south},#{bbox.west},#{bbox.north},#{bbox.east}"
      <<~QL
        [out:json][timeout:#{query_timeout}];
        (
          way["building"](#{box});
          relation["building"](#{box});
        );
        out body;
        >;
        out skel qt;
      QL
    end

    # Returns the buildings, using the cached Overpass response when present
    # (unless bypass_cache is set). Fresh responses are saved to the cache.
    def fetch_overpass
      if !bypass_cache && File.exist?(cache_path)
        warn "using cached Overpass response: #{cache_path}"
        return parse_overpass(File.read(cache_path))
      end
      body = post_query
      buildings = parse_overpass(body)
      save_cache(body)
      buildings
    end

    # The cache file name is a hash of the input coordinates, with the
    # sanitized location name appended when one was given.
    def cache_key
      "#{CACHE_KEY_VERSION}:#{bbox.north},#{bbox.west},#{bbox.south},#{bbox.east}"
    end

    def cache_path
      digest = Digest::SHA256.hexdigest(cache_key)
      suffix = self.class.sanitize_name(name)
      suffix = suffix.empty? ? "" : "-#{suffix}"
      File.join(cache_dir, "#{digest}#{suffix}.json")
    end

    # Human-friendly references stored under a top-level "isocity" key of the
    # cached JSON document, so the file stays parseable by any JSON parser.
    def cache_metadata
      {
        "version" => CACHE_KEY_VERSION,
        "bbox" => {
          "north" => bbox.north, "west" => bbox.west,
          "south" => bbox.south, "east" => bbox.east
        },
        "name" => name.to_s.gsub(/[[:cntrl:]]+/, " ").strip,
        "cached_at" => Time.now.utc.iso8601
      }
    end

    def save_cache(body)
      # Net::HTTP bodies are ASCII-8BIT; the Overpass API serves UTF-8 JSON.
      data = JSON.parse(body.dup.force_encoding(Encoding::UTF_8))
      data["isocity"] = cache_metadata
      FileUtils.mkdir_p(cache_dir)
      File.write(cache_path, JSON.pretty_generate(data))
      warn "cached Overpass response: #{cache_path}"
    end

    # POSTs the query to the Overpass interpreter and returns the raw body.
    def post_query
      response = HTTPX.post(url,
        form: {data: overpass_query},
        headers: {
          "User-Agent" => USER_AGENT,
          "Accept" => "application/json"
        },
        timeout: {
          connect_timeout: 15,
          read_timeout: query_timeout + 120
        })
      # httpx returns an ErrorResponse (instead of raising) on connection
      # failures, timeouts and TLS errors.
      if response.is_a?(HTTPX::ErrorResponse)
        raise Error, "request to Overpass API at #{url} failed: #{response.error.message}"
      end
      unless response.status == 200
        snippet = response.body.to_s.gsub(/\s+/, " ")[0, 200]
        raise Error, "Overpass API at #{url} returned HTTP #{response.status}: #{snippet}"
      end
      response.body.to_s
    rescue HTTPX::Error => e
      raise Error, "request to Overpass API at #{url} failed: #{e.message}"
    end

    def parse_overpass(json_text)
      data = JSON.parse(json_text)
      unless data.is_a?(Hash) && data["elements"].is_a?(Array)
        remark = data.is_a?(Hash) ? data["remark"] : nil
        detail = remark ? ": #{remark}" : " (no elements array)"
        raise Error, "unexpected Overpass API response#{detail}"
      end
      buildings_from_elements(data["elements"])
    rescue JSON::ParserError => e
      raise Error, "could not parse Overpass API response as JSON: #{e.message}"
    end

    def buildings_from_elements(elements)
      nodes = {}
      ways = {}
      building_way_ids = []
      relations = []
      elements.each do |el|
        case el["type"]
        when "node"
          nodes[el["id"]] = [el["lat"], el["lon"]]
        when "way"
          ways[el["id"]] = el["nodes"] if el["nodes"].is_a?(Array)
          building_way_ids << el["id"] if el.dig("tags", "building")
        when "relation"
          relations << el if el.dig("tags", "building")
        end
      end

      member_way_ids = {}
      relation_buildings = relations.filter_map do |rel|
        outer_segments = []
        inner_segments = []
        Array(rel["members"]).each do |member|
          next unless member["type"] == "way"

          node_ids = ways[member["ref"]]
          next if node_ids.nil?

          member_way_ids[member["ref"]] = true
          if member["role"] == "inner"
            inner_segments << node_ids
          else
            outer_segments << node_ids
          end
        end
        rings = (stitch_rings(outer_segments) + stitch_rings(inner_segments))
          .filter_map { |ring| resolve_ring(ring, nodes) }
        Building.new(rel["id"], rings) unless rings.empty?
      end

      way_buildings = building_way_ids.filter_map do |id|
        node_ids = ways[id]
        next if member_way_ids[id] || node_ids.nil?
        next unless node_ids.size >= 4 && node_ids.first == node_ids.last

        ring = resolve_ring(node_ids, nodes)
        Building.new(id, [ring]) if ring
      end

      way_buildings + relation_buildings
    end

    # Joins open way segments end-to-end until each forms a closed ring.
    def stitch_rings(segments)
      pending = segments.map(&:dup)
      rings = []
      until pending.empty?
        ring = pending.shift
        until ring.size >= 4 && ring.first == ring.last
          index = pending.index { |seg| seg.first == ring.last || seg.last == ring.last }
          break if index.nil?

          seg = pending.delete_at(index)
          if seg.first == ring.last
            ring.concat(seg[1..])
          else
            ring.concat(seg.reverse[1..])
          end
        end
        rings << ring if ring.size >= 4 && ring.first == ring.last
      end
      rings
    end

    def resolve_ring(node_ids, nodes)
      coords = node_ids.map { |id| nodes[id] }
      return nil if coords.any?(&:nil?)

      coords
    end

    # Equirectangular projection: x grows east, y grows south (SVG y axis).
    def projection
      lat0 = (bbox.north + bbox.south) / 2.0
      kx = Math.cos(lat0 * Math::PI / 180.0)
      scale = width / ((bbox.east - bbox.west) * kx)
      [kx, scale]
    end

    def project(lat, lon)
      kx, scale = projection
      x = ((lon - bbox.west) * kx * scale).round(2)
      y = ((bbox.north - lat) * scale).round(2)
      [x, y]
    end

    def svg_height
      _kx, scale = projection
      ((bbox.north - bbox.south) * scale).round(2)
    end

    def svg_document(buildings)
      height = svg_height
      stroke = fmt(width / 1200.0 * 0.75)
      lines = [
        %(<?xml version="1.0" encoding="UTF-8"?>),
        %(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{width} #{fmt(height)}" ) +
          %(width="#{width}" height="#{fmt(height)}">),
        %(  <rect x="0" y="0" width="#{width}" height="#{fmt(height)}" fill="#ffffff"/>),
        %(  <g fill="#e8a0a0" fill-opacity="0.7" stroke="#b03030" ) +
          %(stroke-width="#{stroke}" fill-rule="evenodd">)
      ]
      buildings.each do |building|
        subpaths = building.rings.filter_map { |ring| ring_path(ring) }
        lines << %(    <path d="#{subpaths.join(" ")}"/>) unless subpaths.empty?
      end
      lines << "  </g>"
      lines << "</svg>"
      lines.join("\n") + "\n"
    end

    def ring_path(coords)
      data = coords.map { |lat, lon| project(lat, lon) }
        .map { |x, y| "#{fmt(x)},#{fmt(y)}" }
      "M #{data.join(" L ")} Z"
    end

    # Formats a number with at most 2 decimals, without trailing zeros.
    def fmt(number)
      text = format("%.2f", number).sub(/0+\z/, "").sub(/\.\z/, "")
      text.empty? ? "0" : text
    end

    def write_svg(output_path, buildings)
      File.write(output_path, svg_document(buildings))
      buildings.size
    end

    def run(output_path)
      buildings = fetch_overpass
      count = write_svg(output_path, buildings)
      warn "wrote #{output_path}: #{count} building footprint(s) for bbox #{bbox}"
      count
    end

    def self.main(argv)
      options = parse_args(argv)
      bbox = Bbox.new(*options[:coords])
      tool = new(bbox: bbox, url: options[:url], query_timeout: options[:timeout],
        width: options[:width], bypass_cache: options[:bypass_cache], name: options[:name])
      output = options[:output] || "buildings_#{bbox}.svg"
      tool.run(output)
    rescue Error, OptionParser::ParseError => e
      warn "error: #{e.message}"
      exit 1
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  Isocity::BuildingsToSvg.main(ARGV)
end
