# frozen_string_literal: true

require_relative "import_ids"

module BulkImport
  class ContentCache
    class TranslatedRecords
      ID_BATCH_SIZE = 10_000

      attr_reader :import_ids

      def initialize(model)
        @import_ids = ImportIds.new(model)
        @kind = model.model_name.singular
        @key = "#{@kind}_id"
        @localizations = model == Post ? PostLocalization : TopicLocalization
        @connection = ActiveRecord::Base.connection
      end

      # Direct recovery runs without SQLite, switching schemas between batches.
      def translated_ids
        @localizations.distinct.pluck(@key)
      end

      def each_batch(store, step)
        if step
          pid = @connection.raw_connection.backend_pid
          updates = Queue.new
          timer = Thread.new { report_wait(step, pid, updates) }
        end

        store.with_candidates do |candidates|
          @connection.transaction { find_candidates(candidates, step, updates) }
          total = candidates.size
          step&.notice(
            "Checking import IDs for #{total} #{@kind.pluralize(total)} with translations",
          )
          progress = step&.begin_progress(max_progress: total)
          position = 0
          candidates.each_batch do |ids|
            updates&.push(
              "checking import IDs for #{@kind}s #{position + 1}–#{position + ids.size}",
            )
            mappings = @import_ids.for_records(ids)
            if mappings.any?
              updates&.push("reading #{@kind}s #{position + 1}–#{position + ids.size}")
              yield mappings
            end
            position += ids.size
            progress&.update(increment_by: ids.size)
          end
        end
      ensure
        updates&.push(:finished)
        timer&.join
      end

      def backup_rows(mappings)
        return {} if mappings.empty?

        if @kind == "post"
          columns = "src.raw AS source_raw, src.version, loc.raw, loc.post_version"
        else
          columns =
            "src.title AS source_title, src.excerpt AS source_excerpt, first_post.raw AS source_raw, loc.title, loc.excerpt"
          first_post = <<~SQL
            LEFT JOIN posts first_post ON first_post.topic_id = src.id
                 AND first_post.post_number = 1 AND first_post.deleted_at IS NULL
          SQL
        end

        ids = mappings.keys.map { |id| Integer(id) }
        rows = @connection.select_all(<<~SQL)
          SELECT src.id AS record_id, src.locale AS source_locale, #{columns},
                 loc.locale, loc.localizer_user_id, loc.created_at, loc.updated_at
            FROM #{@kind}s src
            JOIN #{@kind}_localizations loc ON loc.#{@kind}_id = src.id
            #{first_post}
           WHERE src.id IN (#{ids.join(",")}) AND src.deleted_at IS NULL
        SQL
        rows.group_by { |row| mappings.fetch(row.fetch("record_id")) }
      end

      private

      def report_wait(step, pid, updates)
        phase = "looking for translations"
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        loop do
          update = updates.pop(timeout: 15)
          break if update == :finished

          if update
            phase = update
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          else
            elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round
            step.notice("Still #{phase} after #{elapsed}s (PostgreSQL PID #{pid})")
          end
        end
      end

      def find_candidates(candidates, step, updates)
        step&.notice("Looking for translations")
        @connection.execute(<<~SQL)
          DECLARE content_cache_ids NO SCROLL CURSOR FOR
          SELECT #{@key} FROM #{@localizations.table_name}
        SQL
        last_report = nil
        loop do
          ids = @connection.select_values("FETCH #{ID_BATCH_SIZE} FROM content_cache_ids")
          break if ids.empty?

          candidates.add(ids)
          updates&.push("looking for translations")
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if !last_report || now - last_report >= 5
            step&.notice("Found #{candidates.size} #{@kind.pluralize(candidates.size)} so far")
            last_report = now
          end
        end
        @connection.execute("CLOSE content_cache_ids")
      end
    end
  end
end
