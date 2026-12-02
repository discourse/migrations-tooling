# frozen_string_literal: true

# What the progress path costs: one partitioned step with millions of items
# that do nothing, so the time is spent reading items and sending progress
# (one progress line per 1,000 items) and each worker's JSON result to the run
# process. Counts the frames (lines) the run process parsed as well as the
# rows.
#
#   BUNDLE_GEMFILE=<checkout>/Gemfile ITEMS=20000000 WORKERS=4 \
#     ruby gems/tooling/benchmarks/progress_throughput.rb

require_relative "support"

module ProgressThroughputBenchmark
  ITEMS = Integer(ENV.fetch("ITEMS", "20000000"))
  WORKERS = Integer(ENV.fetch("WORKERS", "4"))
  # Each worker returns this many strings as its result, so the JSON result
  # line is part of the measurement too.
  RESULT_SIZE = Integer(ENV.fetch("RESULT_SIZE", "10000"))

  class Converter < Migrations::Conversion::Base
  end

  class Counting < Migrations::Conversion::Step
    title "counting"

    def self.combine_results(results, tracker)
    end

    source do
      partition_by :id, from: "items"

      def max_progress
        ProgressThroughputBenchmark::ITEMS
      end

      def partition_boundaries(count)
        size = (ProgressThroughputBenchmark::ITEMS.to_f / count).ceil
        (0...count).map { |index| index * size }
      end

      def items
        lower, upper = chunk
        ((lower || 0)...(upper || ProgressThroughputBenchmark::ITEMS)).each
      end
    end

    processor do
      def process(item)
      end

      def result
        Array.new(ProgressThroughputBenchmark::RESULT_SIZE) { |index| "host-#{index}.example.com" }
      end
    end
  end

  # Counts every line the run process parses, whatever carried it.
  module FrameCounter
    @count = 0
    @mutex = Mutex.new

    class << self
      attr_reader :count

      def increment
        @mutex.synchronize { @count += 1 }
      end
    end

    def parse(line)
      FrameCounter.increment
      super
    end
  end
  Migrations::Conversion::PipeProgressChannel.singleton_class.prepend(FrameCounter)
end

ForkBenchmark.setup

Dir.mktmpdir("progress-throughput") do |dir|
  settings = { intermediate_db: { path: File.join(dir, "intermediate.db") } }
  # A partitioned step takes the budget minus one fork.
  ProgressThroughputBenchmark::Converter.new(settings).run(
    max_parallel_steps: ProgressThroughputBenchmark::WORKERS + 1,
  )

  step_seconds = ForkBenchmark::CoordinatorTimes.durations.fetch("counting")
  ForkBenchmark.report(
    benchmark: "progress_throughput",
    workers: ProgressThroughputBenchmark::WORKERS,
    rows: ProgressThroughputBenchmark::ITEMS,
    frames: ProgressThroughputBenchmark::FrameCounter.count,
    step_s: step_seconds.round(3),
    rows_per_s: (ProgressThroughputBenchmark::ITEMS / step_seconds).round,
  )
end
