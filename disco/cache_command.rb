# frozen_string_literal: true

module MigrationsTooling
  class CacheCommand < DiscourseDisco::CLI::Command
    self.description = "Transfer translations between imports of the same source"

    class Action < DiscourseDisco::CLI::Command
      requires_rails!

      def call
        return print_usage if @options[:help]

        require_relative "../scripts/content_cache/transfer"
        execute(BulkImport::ContentCache.new(progress: $stderr)).each do |key, count|
          puts "#{key}: #{count}"
        end
      end
    end

    class Restore < Action
      self.description = "Restore translations directly from the previous site's backup schema"

      options do
        option "-h/--help", "Print out help."
        option "--from-backup", "Read the PostgreSQL backup schema (required)."
        option "--dry-run", "Count eligible translations without writing."
      end

      def execute(cache)
        unless @options[:from_backup]
          raise MissingPositionalError, "Specify --from-backup to restore translations"
        end
        cache.restore_from_backup(dry_run: @options[:dry_run])
      end
    end

    class Export < Action
      self.description = "Export translations to a SQLite file"

      options do
        option "-h/--help", "Print out help."
        option "--from-backup", "Read the PostgreSQL backup schema."
      end

      one :cache_path, "Output SQLite file"

      def execute(cache)
        require_positional!(cache_path, "cache_path")
        cache.export(cache_path, from_backup: @options[:from_backup])
      rescue Interrupt
        warn "Export interrupted."
        exit 130
      end
    end

    class Import < Action
      self.description = "Apply a SQLite export to the current site"

      options do
        option "-h/--help", "Print out help."
        option "--dry-run", "Count eligible translations without writing."
      end

      one :cache_path, "Input SQLite file"

      def execute(cache)
        require_positional!(cache_path, "cache_path")
        cache.import(cache_path, dry_run: @options[:dry_run])
      end
    end

    class Stats < Action
      self.description = "Count translations in a SQLite export"

      options { option "-h/--help", "Print out help." }

      one :cache_path, "Input SQLite file"

      def execute(cache)
        require_positional!(cache_path, "cache_path")
        cache.stats(cache_path)
      end
    end

    nested :command,
           { "restore" => Restore, "export" => Export, "import" => Import, "stats" => Stats }

    def call
      @command ? @command.call : print_usage
    end
  end
end
