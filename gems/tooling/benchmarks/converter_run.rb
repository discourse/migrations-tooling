# frozen_string_literal: true

# One whole run of the Discourse converter against a local source database.
# Reports the wall time, the peak total Pss of the run's process tree and the
# most processes alive at once. Keeps the IntermediateDB at OUT_DB when given,
# so `compare_output.rb` can compare it with an inline (`--no-fork`) run.
#
#   BUNDLE_GEMFILE=<checkout>/Gemfile DISCOURSE_ROOT=<discourse> \
#     SOURCE_DB=discourse_development [NO_FORK=1] [OUT_DB=/tmp/x.db] \
#     [BUNDLE_CACHE_DIR=/tmp/empty-dir] [ONLY=posts] \
#     ruby gems/tooling/benchmarks/converter_run.rb

require_relative "support"

ForkBenchmark.setup

source_db = ENV.fetch("SOURCE_DB")
no_fork = ENV["NO_FORK"] == "1"
cache_dir = ENV["BUNDLE_CACHE_DIR"]
ForkBenchmark.use_bundle_cache_dir(cache_dir) if cache_dir
cache_warm = ForkBenchmark.bundle_cache_warm?(cache_dir)

# The sampler must not exist while anything forks from the run process, so it
# starts with the scheduler, after the run started its fork server (if any).
module TreeSampling
  class << self
    attr_accessor :sampler
  end

  def run
    TreeSampling.sampler = ForkBenchmark::TreeSampler.new unless ENV["NO_SAMPLER"] == "1"
    super
  end
end
Migrations::Conversion::StepScheduler.prepend(TreeSampling)

Dir.mktmpdir("converter-run") do |dir|
  db_path = ENV["OUT_DB"] || File.join(dir, "intermediate.db")
  Migrations::Database.delete_database(db_path)
  settings = ForkBenchmark.discourse_settings(db_path, source_db)
  only = ENV.fetch("ONLY", "").split(",")

  started = ForkBenchmark.now
  error = nil
  begin
    Migrations::Converters::Discourse::Converter.new(settings).run(
      no_fork:,
      only_steps: only,
      max_parallel_steps: ENV["MAX_PARALLEL"]&.to_i,
    )
  rescue StandardError => e
    error = "#{e.class}: #{e.message.lines.first&.strip}"
  end
  wall = ForkBenchmark.now - started
  sampler = TreeSampling.sampler&.stop

  ForkBenchmark.report(
    benchmark: "converter_run",
    source_db:,
    mode: no_fork ? "inline" : "forked",
    bundle_cache: cache_warm ? "warm" : "cold",
    budget: Migrations::Conversion::WorkerBudget.available,
    wall_s: wall.round(3),
    peak_tree_pss_mb: sampler&.peak_pss&.round(1),
    peak_processes: sampler&.peak_processes,
    error:,
  )
end
