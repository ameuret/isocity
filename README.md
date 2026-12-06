# Isocity

Queries the [Overpass API](https://overpass-api.de/) for the OpenStreetMap
buildings inside a bounding box and renders their footprint polygons as an
SVG file. Responses are cached locally so repeated runs over the same area
work offline.

## Installation

```sh
gem install isocity
```

## Usage

```sh
isocity [options] NORTH WEST SOUTH EAST
isocity --cache FILE [options]
```

Example — plot the buildings around the Hôtel de Ville in Paris:

```sh
isocity -n "Hotel de Ville" -o paris.svg 48.8610 2.3400 48.8590 2.3450
```

Options:

| Option | Description |
| --- | --- |
| `-o`, `--output FILE` | SVG output file (default: `buildings_<N>_<W>_<S>_<E>.svg`) |
| `-u`, `--url URL` | Overpass interpreter URL |
| `-t`, `--timeout SECONDS` | Overpass query timeout |
| `-w`, `--width PIXELS` | SVG width in pixels |
| `-n`, `--name NAME` | Location name, stored in the cache file and appended to its name |
| `-b`, `--bypass-cache` | Ignore the cached response and query the API again |
| `-c`, `--cache FILE` | Load the Overpass response from a local cache file instead of querying the API; the bounding box is read from the file's `isocity` metadata |
| `-h`, `--help` | Show help |

The cache lives in `$XDG_CACHE_HOME/isocity` (default `~/.cache/isocity`).

## Library use

```ruby
require "isocity"

bbox = Isocity::BuildingsToSvg::Bbox.new(48.8610, 2.3400, 48.8590, 2.3450)
tool = Isocity::BuildingsToSvg.new(bbox: bbox, name: "Hotel de Ville")
tool.run("paris.svg")
```

## Development

```sh
bundle install
bundle exec rspec
bundle exec standardrb
```
