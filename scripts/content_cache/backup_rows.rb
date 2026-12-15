# frozen_string_literal: true

module BulkImport
  class ContentCache
    # Called only inside the read-only backup schema. Direct restores supply
    # already validated mappings in batches. File exports stream the whole query.
    class BackupRows
      def initialize(model)
        @kind = model.model_name.singular
        @fields = (model == Post ? PostCustomField : TopicCustomField).where(name: "import_id")
        @connection = ActiveRecord::Base.connection
      end

      def for_ids(ids)
        mappings = @fields.where(id: ids).select("#{@kind}_id AS record_id, value AS original_id")
        @connection.select_all(query(mappings.to_sql))
      end

      def stream(step, &block)
        return enum_for(:stream, step) unless block

        # A PostgreSQL sort or lock wait can take minutes before the first
        # row arrives. The reporter must stay responsive during that query.
        if step
          pid = @connection.raw_connection.backend_pid
          updates = Queue.new
          timer = Thread.new { report_wait(step, pid, updates) }
        end
        fetch_batches(step, updates, &block)
      ensure
        updates&.push(:finished)
        timer&.join
      end

      private

      def report_wait(step, pid, updates)
        phase = "counting import IDs"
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

      def fetch_batches(step, updates)
        total = @fields.count if step
        updates&.push("checking import IDs and reading the first batch")
        @connection.execute(<<~SQL)
          DECLARE content_cache_rows NO SCROLL CURSOR FOR
          #{query(checked_mappings)}
        SQL
        position = 0
        progress = nil
        loop do
          rows = @connection.select_all("FETCH #{BATCH_SIZE} FROM content_cache_rows")
          progress ||= step&.begin_progress(max_progress: total)
          break if rows.empty?

          updates&.push("processing the batch after mapping #{position}")
          rows.each { |row| yield row }
          current = rows.last.fetch("scanned")
          progress&.update(increment_by: current - position)
          position = current
          updates&.push("reading the batch after mapping #{position}")
        end
        @connection.execute("CLOSE content_cache_rows")
        progress&.update(increment_by: total - position) if progress && total > position
      end

      # Check both directions before filtering out untranslated or deleted
      # records. Count through the current ID so skipped mappings advance progress.
      def checked_mappings
        <<~SQL
          SELECT #{@kind}_id AS record_id,
                 COUNT(*) OVER (ORDER BY #{@kind}_id) AS scanned,
                 CASE WHEN COUNT(*) OVER (PARTITION BY #{@kind}_id) = 1
                       AND COUNT(*) OVER (PARTITION BY value) = 1
                       AND btrim(value) <> '' THEN value END AS original_id
          FROM #{@fields.table_name}
          WHERE name = 'import_id'
        SQL
      end

      def query(mappings)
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

        <<~SQL
          SELECT m.*, src.locale AS source_locale, #{columns},
                 loc.locale, loc.localizer_user_id, loc.created_at, loc.updated_at
            FROM (#{mappings}) m
            LEFT JOIN #{@kind}s src ON src.id = m.record_id AND src.deleted_at IS NULL
                 AND m.original_id IS NOT NULL
            LEFT JOIN #{@kind}_localizations loc ON loc.#{@kind}_id = src.id
            #{first_post}
           WHERE m.original_id IS NULL OR src.locale <> '' OR loc.id IS NOT NULL
           ORDER BY m.record_id
        SQL
      end
    end
  end
end
