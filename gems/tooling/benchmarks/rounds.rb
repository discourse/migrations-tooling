# frozen_string_literal: true

# Runs one benchmark script against several checkouts, round after round, and
# alternates the order of the checkouts in each round, so a slow phase of the
# machine doesn't always hit the same checkout. Prints the best and median of
# every numeric field per checkout.
#
#   ruby gems/tooling/benchmarks/rounds.rb --rounds 5 \
#     --rev main=/path/to/main-checkout --rev branch=/path/to/branch-checkout \
#     [--out results.jsonl] gems/tooling/benchmarks/step_start_latency.rb
#
# Environment variables (SOURCE_DB=..., BIG_ROWS=...) pass through to the
# script. Each script runs with `BUNDLE_GEMFILE` set to the checkout's Gemfile,
# so it loads that checkout's gems. A field whose best value is the lowest
# (times, memory) is marked with "low"; rows_per_s is the one where higher wins.

require "json"
require "optparse"
require "tempfile"

options = { rounds: 5, revisions: [], out: nil }
OptionParser
  .new do |parser|
    parser.on("--rounds N", Integer) { |value| options[:rounds] = value }
    parser.on("--rev NAME=PATH") do |value|
      name, path = value.split("=", 2)
      options[:revisions] << [name, File.expand_path(path)]
    end
    parser.on("--out PATH") { |value| options[:out] = value }
  end
  .parse!

script = File.expand_path(ARGV.fetch(0) { abort "usage: rounds.rb [options] SCRIPT" })
abort "give at least one --rev NAME=PATH" if options[:revisions].empty?

HIGHER_IS_BETTER = %w[rows_per_s].freeze

def run_once(script, name, path)
  out = Tempfile.new("bench-out")
  log = Tempfile.new("bench-log")
  env = {
    "BUNDLE_GEMFILE" => File.join(path, "Gemfile"),
    "BENCH_REVISION" => name,
    "BENCH_OUT" => out.path,
  }
  ok = system(env, RbConfig.ruby, script, out: log.path, err: log.path)
  line = File.read(out.path).lines.last
  unless ok && line
    warn "#{name}: run failed, last output:\n#{File.read(log.path).lines.last(15).join}"
    return nil
  end
  JSON.parse(line)
ensure
  out&.close!
  log&.close!
end

results = Hash.new { |hash, key| hash[key] = [] }
options[:rounds].times do |round|
  order = round.even? ? options[:revisions] : options[:revisions].reverse
  order.each do |name, path|
    result = run_once(script, name, path)
    next unless result

    results[name] << result
    if options[:out]
      File.write(options[:out], "#{JSON.generate(result.merge("round" => round + 1))}\n", mode: "a")
    end
  end
  warn "round #{round + 1} done"
end

def median(values)
  sorted = values.sort
  middle = sorted.size / 2
  sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
end

results.each do |name, runs|
  fields = runs.first.select { |_key, value| value.is_a?(Numeric) }.keys
  summary =
    fields.map do |field|
      values = runs.map { |run| run[field] }.compact
      best = HIGHER_IS_BETTER.include?(field) ? values.max : values.min
      "#{field} best #{best} median #{median(values).round(3)} (#{values.min}..#{values.max})"
    end
  errors = runs.filter_map { |run| run["error"] }.uniq
  puts "#{name} (#{runs.size} runs): #{summary.join("; ")}"
  puts "  errors: #{errors.join(" | ")}" unless errors.empty?
end
