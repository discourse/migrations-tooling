# frozen_string_literal: true

module Migrations
  module Conversion
    # Runs one step on its own thread for the {StepScheduler}. The {ForkServer}
    # starts a job process for the step ({StepJob}), which forks the workers of a
    # partitioned step or runs a single worker itself. Under `--no-fork` the
    # single worker runs inline. Each worker builds the step, opens its own
    # source, reads its rows, and writes them to its own shard.
    #
    # A partitioned step is split into many more chunks than workers. The
    # workers claim them from a shared {ChunkQueue} as they go idle, so a worker
    # with cheap chunks keeps pulling more and the slow ones don't drag out the
    # end. The coordinator knows the step's total up front, so the workers only
    # report their progress.
    #
    # Only when the job and every worker exited cleanly with complete output do
    # the results reach the step's reducer and the shards the {Consolidator},
    # which merges them into the run database on a background thread, so the
    # step doesn't wait for its own merge.
    #
    # The coordinator opens a source only briefly, to work out the plan (the
    # total row count, plus the chunk boundaries for a partitioned step). For a
    # step that had to wait for forks, the scheduler computes the plan ahead of
    # time ({StepScheduler#preplan}), overlapping the counting with the steps
    # still holding the budget.
    class StepCoordinator
      class WorkerCrashedError < StandardError
      end

      # How many chunks each fork gets for a partitioned step. More chunks means
      # finer work stealing (a shorter tail) but a bit more overhead. Eight is a
      # good balance.
      CHUNKS_PER_FORK = 8

      # The chunk boundaries and the step's total row count, from one source opened
      # only here. Boundaries are empty for an unpartitioned step (one worker reads
      # the whole source). The workers don't know the total once they start claiming
      # chunks, so the coordinator counts it up front (`max_progress` with no chunk set
      # counts the whole source). Runs on the coordinator's thread — or, for a
      # fork-starved step, on the scheduler's planner thread while other steps run.
      #
      # @return [Array(Array, Integer)] `[boundaries, total]`
      def self.compute_plan(step_class:, step_factory:, fork_count:)
        step = step_factory.call(step_class)
        begin
          source = step.source
          boundaries =
            fork_count > 1 ? source.partition_boundaries(fork_count * CHUNKS_PER_FORK) : []
          [boundaries, source.max_progress]
        ensure
          step.source.cleanup
        end
      end

      attr_reader :step_class

      # @param step_class [Class<Step>] the step this coordinator runs
      # @param step_factory [#call] builds a step from its class, `->(step_class) { step }`,
      #   for planning (the source only) and for the inline worker
      # @param shared_args [#call, nil] the step's shared data for the inline worker (see {StepJob})
      # @param fork_server [ForkServer, nil] nil runs the single worker inline (`--no-fork`)
      # @param reporter [MiniProgress::Reporter] receives the step's progress and notices
      # @param scheduler [StepScheduler] told about a step-level failure for the run summary
      # @param shard_manager [ShardManager] hands out and discards the per-worker shard DBs
      # @param consolidator [Consolidator] merges the finished shards in the background
      # @param fork_count [Integer] how many workers to start (1 for an unpartitioned step)
      # @param plan [#value, nil] a precomputed `[boundaries, total]` plan the
      #   scheduler started while the step waited for forks (a Thread; `value`
      #   waits if the counting is still running and re-raises a planning failure
      #   into the step's normal failure path). Nil computes the plan here.
      def initialize(
        step_class:,
        step_factory:,
        reporter:,
        scheduler:,
        shard_manager:,
        consolidator:,
        fork_server: nil,
        shared_args: nil,
        fork_count: 1,
        plan: nil
      )
        @step_class = step_class
        @step_factory = step_factory
        @shared_args = shared_args
        @fork_server = fork_server
        @reporter = reporter
        @scheduler = scheduler
        @shard_manager = shard_manager
        @consolidator = consolidator
        @fork_count = fork_count
        @plan = plan
      end

      # @return [Symbol] the step's outcome, `:done` or `:failed`
      def run
        @step_handle = @reporter.start_step(@step_class.title)
        outcome = :done
        shards = []
        handed_off = false

        begin
          # `finish` reads `$!` in its ensure, so the work must raise inside this
          # inner begin, before the rescue below clears it.
          begin
            run_workers(shards)
            @consolidator.enqueue(shards)
            handed_off = true
          ensure
            error = $!
            @step_handle.notice(failure_notice(error)) if error.is_a?(StandardError)
            @step_handle.finish
          end
        rescue StandardError => e
          outcome = :failed
          @scheduler.record_failure(@step_class, e)
        ensure
          shards.each { |shard_path| @shard_manager.discard(shard_path) } unless handed_off
        end

        outcome
      end

      private

      def run_workers(shards)
        return run_inline(shards) unless @fork_server

        boundaries, total = resolve_plan
        worker_count = boundaries.empty? ? 1 : [boundaries.size, @fork_count].min
        # Hand back any forks we won't use (fewer chunks than forks) right away.
        @scheduler.release_forks(@step_class, @fork_count - worker_count)
        @step_handle.report_concurrency(worker_count) if worker_count > 1
        worker_count.times { shards << @shard_manager.create_shard }

        # Boundaries the source returns as Time, Date or BigDecimal cross as their
        # `to_s`, the text the Postgres adapter's `chunk_filter` puts into its SQL anyway.
        job = @fork_server.start_job(step: @step_class.name, shards:, boundaries:)
        begin
          @step_handle.with_progress(max_progress: total) do |progress|
            results = drain(job, worker_count, progress)
            reduce_results(results, progress)
          end
        ensure
          job.close
        end
      end

      def run_inline(shards)
        shard_path = @shard_manager.create_shard
        shards << shard_path

        _boundaries, total = resolve_plan
        @step_handle.with_progress(max_progress: total) do |progress|
          channel = InlineProgressChannel.new(progress)
          step_job = StepJob.new(step_factory: @step_factory, shared_args: @shared_args)
          StepRunner.new(step: step_job.build_step(@step_class), shard_path:, channel:).run
          reduce_results([channel.result].compact, progress)
        end
      end

      def resolve_plan
        return @plan.value if @plan

        self.class.compute_plan(
          step_class: @step_class,
          step_factory: @step_factory,
          fork_count: @fork_count,
        )
      end

      # Reads the job's output until it ends, then checks how the job and its
      # workers exited.
      # @return [Array] the workers' results
      def drain(job, worker_count, progress)
        results = {}
        exits = {}

        job.each do |message|
          if message.is_a?(ForkServer::Job::WorkerExit)
            worker_finished(worker_count - exits.size - 1)
            exits[message.index] = message
          else
            consume(message, progress, results)
          end
        end
        raise job.error if job.error
        check_workers(job.status, worker_count, exits)
        results.values
      end

      def check_workers(job_status, worker_count, exits)
        failures = []
        if worker_count == 1 # the job ran it itself
          failures << "worker 0 #{job_status}" if job_status != ForkServer::SUCCESS
        else
          worker_count.times do |index|
            worker_exit = exits[index]
            if worker_exit.nil?
              failures << "worker #{index} without exit status"
            elsif worker_exit.status != ForkServer::SUCCESS
              failures << "worker #{index} #{worker_exit.status}"
            elsif worker_exit.partial
              failures << "worker #{index} ended in the middle of a line"
            end
          end
          failures << "job #{job_status}" if job_status != ForkServer::SUCCESS
        end
        return if failures.empty?

        raise WorkerCrashedError,
              "#{@step_class.title} failed (#{failures.join("; ")}). " \
                "Check the error output above for the cause."
      end

      # Consumes one pipe line. {PipeProgressChannel} owns the line format in both
      # directions; this side only dispatches on what it parsed.
      def consume(line, progress, results)
        kind, index, *data = PipeProgressChannel.parse(line)

        case kind
        when :progress
          increment, warnings, errors = data
          progress.update(increment_by: increment, warning_count: warnings, error_count: errors)
        when :result
          if results.key?(index)
            raise WorkerCrashedError, "Worker #{index} of #{@step_class.title} sent two results"
          end
          results[index] = data.first
        end
      end

      # Once the workers are done, hand their collected results to the step's
      # reducer (if it defines one) under the run DB's single-writer discipline, so
      # any log entries it writes don't race a background merge. The reducer logs
      # through a StepTracker, so the step's tally can't miss what it logs — the
      # counts come from the logging itself, not from a hand-maintained return
      # value. The step's live progress has already ended, so the tracker's
      # warning/error counts feed back as one final progress update, lifting the
      # step row before it's marked finished.
      def reduce_results(results, progress)
        return unless @step_class.respond_to?(:combine_results)

        tracker = StepTracker.new
        @consolidator.with_writer { @step_class.combine_results(results, tracker) }

        stats = tracker.stats
        return if stats.warning_count <= 0 && stats.error_count <= 0

        progress.update(
          increment_by: 0,
          warning_count: stats.warning_count,
          error_count: stats.error_count,
        )
      end

      # Runs when a worker finishes: drop the live fork count and give its fork back
      # to the scheduler, so another step can use the free core while the slower
      # workers keep going.
      def worker_finished(still_running)
        @step_handle.report_concurrency(still_running)
        @scheduler.release_forks(@step_class, 1)
      end

      def failure_notice(error)
        "#{error.class}: #{error.message}"
      end
    end
  end
end
