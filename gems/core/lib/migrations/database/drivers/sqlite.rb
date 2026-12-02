# frozen_string_literal: true

require "extralite"
require "fileutils"

module Migrations
  module Database
    module Drivers
      # Reopenable SQLite connections are closed while workers are forked.
      class Sqlite
        # @param path [String] the database file; missing parent directories are
        #   created on open unless it is read-only
        # @param journal_mode [String] the SQLite journal mode
        # @param reopenable [Boolean] close and reopen the database around forks
        # @param read_only [Boolean] open an existing file without changing it
        # @param statement_cache [PreparedStatementCache, nil] cleared on close,
        #   because its statements belong to the closed handle
        def initialize(
          path:,
          journal_mode: "wal",
          reopenable: false,
          read_only: false,
          statement_cache: nil
        )
          @path = path
          @journal_mode = journal_mode
          @reopenable = reopenable
          @read_only = read_only
          @statement_cache = statement_cache
        end

        def fork_policy
          @reopenable ? :reopen : :forbid_fork
        end

        # One thread may read while another writes, like the uploads pipeline's
        # producer and writer threads.
        def shared_operations?
          true
        end

        def open
          FileUtils.mkdir_p(File.dirname(@path)) unless @read_only
          # Extralite 3.1.0 does not finalize cached statements on close. This can
          # leave the WAL unflushed. `legacy` skips Extralite's own setup, which
          # switches the file to WAL and cannot run on a read-only handle.
          Extralite::Database.new(
            @path,
            read_only: @read_only,
            legacy: @read_only,
            stmt_cache: false,
          )
        end

        def configure(connection)
          pragmas = { busy_timeout: 60_000, temp_store: "memory", cache_size: -10_000 }
          unless @read_only
            pragmas.merge!(journal_mode: @journal_mode, synchronous: "off", locking_mode: "normal")
          end
          connection.pragma(pragmas)
        end

        def check_before_fork!(connection)
          if connection.transaction_active?
            raise Lifecycle::UnsafeForkError,
                  "SQLite has an active transaction; cannot reopen it safely"
          end

          if attached_databases?(connection)
            raise Lifecycle::UnsafeForkError,
                  "SQLite has an attached database; cannot reopen it safely"
          end

          if temporary_schema?(connection)
            raise Lifecycle::UnsafeForkError,
                  "SQLite has a temporary schema; cannot reopen it safely"
          end
        end

        def close(connection)
          @statement_cache&.clear
          connection.close unless connection.closed?
        end

        private

        def attached_databases?(connection)
          connection.query_single_splat(<<~SQL) > 0
            SELECT COUNT(*)
            FROM pragma_database_list
            WHERE name NOT IN ('main', 'temp')
          SQL
        end

        def temporary_schema?(connection)
          connection.query_single_splat(<<~SQL) > 0
            SELECT COUNT(*)
            FROM sqlite_temp_master
          SQL
        end
      end
    end
  end
end
