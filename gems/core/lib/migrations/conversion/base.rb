# frozen_string_literal: true

module Migrations
  module Conversion
    class Base
      attr_accessor :settings

      # For converters that read files from a Discourse install, so that
      # `convert` can refuse them when the tooling runs on its own.
      def self.requires_discourse!
        @requires_discourse = true
      end

      def self.requires_discourse?
        return true if @requires_discourse == true
        superclass.respond_to?(:requires_discourse?) && superclass.requires_discourse?
      end

      def initialize(settings)
        @settings = settings
      end

      def run(only_steps: [], skip_steps: [], max_parallel_steps: nil, no_fork: false)
        if respond_to?(:setup)
          puts "Initializing..."
          # Runs before the fork server starts, so it must leave no database
          # connection open and no thread running.
          setup
        end

        # Every worker comes from the fork server, which must start before the run
        # opens its database or starts a thread.
        unless no_fork
          job =
            StepJob.new(step_factory: method(:create_step), shared_args: method(:shared_step_args))
          fork_server = ForkServer.start(handler: job)
        end
        create_database

        # Titles are known from the step classes (no instantiation, no queries),
        # so the reporter can reserve its title column up front. The steps
        # themselves are built and sized lazily, when they run.
        step_classes = filter_steps(steps, only_steps, skip_steps)
        @reporter = MiniProgress::Factory.build(titles: step_classes.map(&:title))

        StepScheduler.new(
          step_classes:,
          reporter: @reporter,
          step_factory: method(:create_step),
          shared_args: method(:shared_step_args),
          fork_server:,
          shard_manager: @shard_manager,
          writer: @writer,
          budget: WorkerBudget.available, # usable CPUs minus one for the parent + merges
          max_parallel_steps:,
        ).run
      rescue SignalException
        @aborted = true
        exit(130)
      ensure
        fork_server&.stop
        Database::IntermediateDB.close
        @shard_manager&.cleanup
        # Restore the terminal (and flush the final frame) before printing the
        # run-level abort line, so it lands cleanly below the reporter output
        # instead of fighting the live region.
        @reporter&.close
        STDERR.puts "\n#{I18n.t("cli.aborted")}" if @aborted
      end

      def steps
        step_class = Step
        current_module = self.class.name.deconstantize.constantize

        classes =
          current_module
            .constants
            .map { |c| current_module.const_get(c) }
            .select { |klass| klass.is_a?(Class) && klass < step_class }

        # Unlike the importer, the full step set is sorted here and the
        # `--only`/`--skip` filtering happens afterwards (see `filter_steps` in
        # `run`). This is intentional: re-running a single step via `--only`
        # has to keep working even when that step declares dependencies.
        TopologicalSorter.sort(classes)
      end

      # Arguments every worker of `step_class` gets on its own, like a source
      # connection. Also used to build the step's source when the run plans it,
      # so keep data that takes long to load in {#shared_step_args}.
      # @return [Hash]
      def step_args(step_class)
        {}
      end

      # Data every worker of `step_class` needs and that takes long to load, like
      # all usernames. It is loaded once per step, in the step's job process, and
      # its workers share it. Close any connection opened to load it.
      # @return [Hash]
      def shared_step_args(step_class)
        {}
      end

      private

      def create_database
        db_path = File.expand_path(settings[:intermediate_db][:path], Migrations.root_path)
        Database.migrate(db_path, migrations_path: Database::INTERMEDIATE_DB_SCHEMA_PATH)

        @shard_manager =
          ShardManager.new(
            canonical_path: db_path,
            migrations_path: Database::INTERMEDIATE_DB_SCHEMA_PATH,
          )
        @writer = Database::Connection.new(path: db_path)
        Database::IntermediateDB.setup(@writer)
      end

      def create_step(step_class, **shared_args)
        step_class.new({ settings: }.merge(step_args(step_class), shared_args))
      end

      def filter_steps(step_classes, only_steps, skip_steps)
        ClassFilter.filter(step_classes, only: only_steps, skip: skip_steps)
      end
    end
  end
end
