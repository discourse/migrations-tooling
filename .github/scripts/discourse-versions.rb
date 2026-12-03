# frozen_string_literal: true

require "json"
require "rubygems/version"

# The plugin's minimum core version excludes release lines that still ship
# their own tooling. versions.json lists release lines by year and month.
plugin = File.read(File.expand_path("../../plugin.rb", __dir__))
minimum_line = plugin.match(/^# required_version: (\d+\.\d+)\b/).captures.first
first_plugin_release = Gem::Version.new(minimum_line)
releases =
  JSON
    .parse(File.read(ARGV.fetch(0)))
    .filter_map do |version, metadata|
      next unless metadata.fetch("released") && metadata.fetch("supported")
      next if Gem::Version.new(version) < first_plugin_release

      "release/#{version}"
    end
puts JSON.generate(["main", *releases])
