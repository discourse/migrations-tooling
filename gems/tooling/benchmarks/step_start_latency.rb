# frozen_string_literal: true

# How long a step waits for its worker: from the moment the step's coordinator
# starts until the worker runs its processor's `setup`. The steps are tiny and
# have no database, so the number is the cost of starting a worker.
#
# With BIG_ROWS > 0 the tiny steps depend on a step that writes that many rows,
# so they start while the run process merges its shard into the run database
# on the consolidator thread. That is the "run DB busy" case.
#
#   BUNDLE_GEMFILE=<checkout>/Gemfile STEPS=40 BIG_ROWS=0 \
#     ruby gems/tooling/benchmarks/step_start_latency.rb

require_relative "support"

module StartLatencyBenchmark
  STEP_COUNT = Integer(ENV.fetch("STEPS", "40"))
  BIG_ROWS = Integer(ENV.fetch("BIG_ROWS", "0"))
  MAX_PARALLEL = Integer(ENV.fetch("MAX_PARALLEL", "4"))

  class Converter < Migrations::Conversion::Base
  end

  # Written by the workers: one line per step, with the time `setup` ran.
  LOG_PATH = File.join(Dir.mktmpdir("start-latency"), "setup.log")

  if BIG_ROWS > 0
    class Big < Migrations::Conversion::Step
      title "big"

      source do
        def max_progress
          StartLatencyBenchmark::BIG_ROWS
        end

        def items
          (1..StartLatencyBenchmark::BIG_ROWS).each
        end
      end

      processor do
        def process(item)
          Migrations::Database::IntermediateDB.insert(
            "INSERT INTO muted_users (user_id, muted_user_id) VALUES (?, ?)",
            item,
            item,
          )
        end
      end
    end
  end

  STEP_COUNT.times do |index|
    step =
      Class.new(Migrations::Conversion::Step) do
        title format("tiny %02d", index)

        source do
          def max_progress
            1
          end

          def items
            [1]
          end
        end

        processor do
          def setup
            line = "#{self.class.module_parent.title}\t#{ForkBenchmark.now}\n"
            File.write(StartLatencyBenchmark::LOG_PATH, line, mode: "a")
          end

          def process(item)
          end
        end
      end
    const_set(format("Tiny%02d", index), step)
    # `depends_on` resolves the name in the step's module, so it needs a named class.
    step.depends_on(:big) if BIG_ROWS > 0
  end
end

ForkBenchmark.setup

Dir.mktmpdir("start-latency-db") do |dir|
  settings = { intermediate_db: { path: File.join(dir, "intermediate.db") } }
  started = ForkBenchmark.now
  StartLatencyBenchmark::Converter.new(settings).run(
    max_parallel_steps: StartLatencyBenchmark::MAX_PARALLEL,
  )
  wall = ForkBenchmark.now - started

  setups =
    File
      .readlines(StartLatencyBenchmark::LOG_PATH, chomp: true)
      .to_h do |line|
        title, time = line.split("\t")
        [title, time.to_f]
      end
  starts = ForkBenchmark::CoordinatorTimes.starts
  latencies_ms =
    setups.filter_map { |title, time| (time - starts[title]) * 1000 if title.start_with?("tiny") }

  ForkBenchmark.report(
    benchmark: "step_start_latency",
    scenario: StartLatencyBenchmark::BIG_ROWS > 0 ? "run_db_busy" : "idle",
    steps: latencies_ms.size,
    median_ms: ForkBenchmark.median(latencies_ms).round(2),
    p90_ms: ForkBenchmark.percentile(latencies_ms, 0.9).round(2),
    max_ms: latencies_ms.max.round(2),
    wall_s: wall.round(3),
  )
end
