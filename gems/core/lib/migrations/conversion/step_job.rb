# frozen_string_literal: true

module Migrations
  module Conversion
    # Runs one step in its job process, which the fork server starts. The job
    # loads the step's shared data once (the converter's `shared_step_args`,
    # e.g. all usernames for the Posts step), so the workers it forks share that
    # data copy-on-write. A step with one worker runs in the job process itself.
    class StepJob
      class UnknownStepError < StandardError
      end

      # @param step_factory [#call] builds a step: `->(step_class, **shared_args) { step }`
      # @param shared_args [#call, nil] `->(step_class) { Hash }`
      def initialize(step_factory:, shared_args: nil)
        @step_factory = step_factory
        @shared_args = shared_args
      end

      # Also builds the step for planning and the inline worker's under `--no-fork`.
      def build_step(step_class, shared_args = shared_args_for(step_class))
        @step_factory.call(step_class, **shared_args)
      end

      # @param request [Hash] `step` (class name), `shards` (one per worker) and
      #   `boundaries` (the chunk lower bounds, empty for an unpartitioned step)
      # @param connection [IO] where progress, results and worker exits go
      def call(request, connection)
        step_class = resolve(request.fetch(:step))
        shards = request.fetch(:shards)
        boundaries = request.fetch(:boundaries)
        shared_args = shared_args_for(step_class)
        chunk_queue = ChunkQueue.filled(boundaries.size) if boundaries.any?

        if shards.size == 1
          channel = PipeProgressChannel.new(connection)
          return run_worker(step_class, shared_args, shards.first, channel, chunk_queue, boundaries)
        end

        # The workers' garbage collector must not touch the shared data's pages,
        # or they stop being shared (see CompactStringSet).
        Process.warmup if shared_args.any?
        ForkServer.run_workers(shards.size, connection) do |index, output|
          channel = PipeProgressChannel.new(output, index:)
          run_worker(step_class, shared_args, shards[index], channel, chunk_queue, boundaries)
        end
      ensure
        chunk_queue&.close
      end

      private

      def shared_args_for(step_class)
        @shared_args ? @shared_args.call(step_class) : {}
      end

      # Step classes are known only if they existed when the server started.
      def resolve(name)
        step_class = Object.const_get(name) if Object.const_defined?(name)
        return step_class if step_class.is_a?(Class) && step_class < Step

        raise UnknownStepError,
              "The fork server doesn't know the step #{name}. Steps must be defined " \
                "before the fork server starts."
      end

      # Without a chunk queue the worker reads the whole source.
      def run_worker(step_class, shared_args, shard_path, channel, chunk_queue, boundaries)
        read = chunk_queue ? { chunks: claim_chunks(chunk_queue, boundaries) } : {}
        StepRunner.new(step: build_step(step_class, shared_args), shard_path:, channel:, **read).run
      end

      # A lazy stream of chunks pulled off the shared queue, one each time the
      # worker asks for the next.
      def claim_chunks(chunk_queue, boundaries)
        Enumerator.new do |yielder|
          while (index = chunk_queue.claim)
            yielder << [boundaries[index], boundaries[index + 1]]
          end
        end
      end
    end
  end
end
