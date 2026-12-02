# frozen_string_literal: true

# Memory of the Posts step's workers. Runs only the Posts step of the Discourse
# converter; every worker, once it has converted its posts, runs the GC three
# times and records its own Rss/Pss/private memory. Meanwhile a sampler in the
# run process records the peak total Pss of the whole process tree (run, fork
# server, job process and workers).
#
# Use a source with a large users table (the usernames set is the big shared
# structure) and enough posts that every worker uses it.
#
#   BUNDLE_GEMFILE=<checkout>/Gemfile DISCOURSE_ROOT=<discourse> \
#     SOURCE_DB=<db with 1M users> ruby gems/tooling/benchmarks/posts_memory.rb

require_relative "support"

ForkBenchmark.setup

WORKER_LOG = File.join(Dir.mktmpdir("posts-memory"), "workers.jsonl")

module MeasureAfterUse
  def cleanup
    3.times { GC.start }
    stats = ForkBenchmark.smaps
    line = {
      rss: stats["Rss"],
      pss: stats["Pss"],
      private: ForkBenchmark.private_mb(stats),
      names: mention_names&.size,
    }
    File.write(WORKER_LOG, "#{JSON.generate(line)}\n", mode: "a")
    super
  end
end
Migrations::Converters::Discourse::Posts.processor_class.prepend(MeasureAfterUse)

module TreeSampling
  class << self
    attr_accessor :sampler
  end

  def run
    TreeSampling.sampler = ForkBenchmark::TreeSampler.new
    super
  end
end
Migrations::Conversion::StepScheduler.prepend(TreeSampling)

Dir.mktmpdir("posts-memory-db") do |dir|
  settings =
    ForkBenchmark.discourse_settings(File.join(dir, "intermediate.db"), ENV.fetch("SOURCE_DB"))
  started = ForkBenchmark.now
  Migrations::Converters::Discourse::Converter.new(settings).run(
    only_steps: ["posts"],
    max_parallel_steps: ENV["MAX_PARALLEL"]&.to_i,
  )
  wall = ForkBenchmark.now - started
  sampler = TreeSampling.sampler.stop

  workers = File.readlines(WORKER_LOG).map { |line| JSON.parse(line) }
  ForkBenchmark.report(
    benchmark: "posts_memory",
    source_db: ENV.fetch("SOURCE_DB"),
    bundle_cache: ForkBenchmark.bundle_cache_warm? ? "warm" : "cold",
    workers: workers.size,
    usernames: workers.first&.fetch("names"),
    worker_rss_mb: ForkBenchmark.median(workers.map { |w| w["rss"] }).round(1),
    worker_pss_mb: ForkBenchmark.median(workers.map { |w| w["pss"] }).round(1),
    worker_private_mb: ForkBenchmark.median(workers.map { |w| w["private"] }).round(1),
    peak_tree_pss_mb: sampler.peak_pss.round(1),
    peak_processes: sampler.peak_processes,
    wall_s: wall.round(3),
  )
end
