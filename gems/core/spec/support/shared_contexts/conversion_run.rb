# frozen_string_literal: true

require "extralite"
require "timeout"

# A run database with a few plain tables, a shard manager, and `run_scheduler`,
# which runs steps through the scheduler and a fork server like `Base#run` does.
RSpec.shared_context "with a conversion run" do
  around do |example|
    Dir.mktmpdir do |storage_path|
      @db_path = File.join(storage_path, "intermediate.db")
      migrations_path = File.join(storage_path, "migrations")
      FileUtils.mkdir_p(migrations_path)
      File.write(File.join(migrations_path, "001-schema.sql"), <<~SQL)
          CREATE TABLE topics (id INTEGER);
          CREATE TABLE users (id INTEGER);
          CREATE TABLE notes (id INTEGER, body TEXT NOT NULL);
          CREATE TABLE keyed (id INTEGER PRIMARY KEY, label TEXT);
          CREATE TABLE log_entries (created_at TEXT, type INTEGER, message TEXT, exception TEXT, details TEXT);
        SQL
      Migrations::Database.migrate(@db_path, migrations_path:)

      # The shard template is migrated fresh from the same schema (no data), so
      # shards stay empty even when the run DB already has rows.
      @shard_manager =
        Migrations::Conversion::ShardManager.new(canonical_path: @db_path, migrations_path:)
      @writer = Migrations::Database::Connection.new(path: @db_path)
      Migrations::Database::IntermediateDB.setup(@writer)
      begin
        example.run
      ensure
        Migrations::Database::IntermediateDB.close
        @shard_manager.cleanup
      end
    end
  end

  # Starts the fork server the way `Base#run` does: after the example defined
  # its steps, so the server knows them, and before the run opens its database.
  # A hanging run fails the example instead of blocking the suite.
  def run_scheduler(step_factory:, no_fork: false, shared_args: nil, **options)
    # Rows an example wrote first are committed, and the server doesn't inherit
    # the connection.
    Migrations::Database::IntermediateDB.close
    unless no_fork
      handler = Migrations::Conversion::StepJob.new(step_factory:, shared_args:)
      server = Migrations::ForkServer.start(handler:)
    end
    @writer = Migrations::Database::Connection.new(path: @db_path)
    Migrations::Database::IntermediateDB.setup(@writer)

    with_deadline(30) do
      Migrations::Conversion::StepScheduler.new(
        step_factory:,
        shared_args:,
        shard_manager: @shard_manager,
        writer: @writer,
        fork_server: server,
        **options,
      ).run
    end
  ensure
    server&.stop
  end

  def rows(table)
    db = Extralite::Database.new(@db_path)
    db.query_splat("SELECT id FROM #{table} ORDER BY id")
  ensure
    db.close if db
  end
end
