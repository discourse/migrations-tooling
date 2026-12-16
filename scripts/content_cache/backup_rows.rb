# frozen_string_literal: true

module BulkImport
  class ContentCache
    # Called only inside the read-only backup schema.
    class BackupRows
      ID_BATCH_SIZE = 10_000

      attr_reader :ambiguous_mappings

      def initialize(model)
        @ambiguous_mappings = 0
        @kind = model.model_name.singular
        @key = "#{@kind}_id"
        @fields = (model == Post ? PostCustomField : TopicCustomField).where(name: "import_id")
        @connection = ActiveRecord::Base.connection
      end

      def for_ids(ids)
        rows_for(@fields.where(id: ids).pluck(@key, :value).to_h)
      end

      def each_batch(store, step)
        if step
          pid = @connection.raw_connection.backend_pid
          updates = Queue.new
          timer = Thread.new { report_wait(step, pid, updates) }
        end

        store.with_candidates do |candidates|
          find_candidates(candidates, step, updates)
          total = candidates.size
          step&.notice(
            "Checking import IDs for #{total} #{@kind.pluralize(total)} with a locale or translation",
          )
          progress = step&.begin_progress(max_progress: total)
          position = 0
          candidates.each_batch do |ids|
            updates&.push(
              "checking import IDs for #{@kind}s #{position + 1}–#{position + ids.size}",
            )
            mappings = checked_mappings(ids)
            if mappings.any?
              updates&.push("reading #{@kind}s #{position + 1}–#{position + ids.size}")
              yield rows_for(mappings)
            end
            position += ids.size
            progress&.update(increment_by: ids.size)
          end
        end
      ensure
        updates&.push(:finished)
        timer&.join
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

      # A site can have millions of import IDs but only a few translations.
      # Scan the two narrow ID projections independently, without a join or sort.
      def find_candidates(candidates, step, updates)
        last_report = nil
        {
          "translations" => "SELECT #{@kind}_id FROM #{@kind}_localizations",
          "source locales" =>
            "SELECT id FROM #{@kind}s WHERE locale IS NOT NULL AND locale <> '' AND deleted_at IS NULL",
        }.each do |label, sql|
          phase = "looking for #{label}"
          step&.notice("Looking for #{label}")
          updates&.push(phase)
          @connection.execute("DECLARE content_cache_ids NO SCROLL CURSOR FOR #{sql}")
          loop do
            ids = @connection.select_values("FETCH #{ID_BATCH_SIZE} FROM content_cache_ids")
            break if ids.empty?

            candidates.add(ids)
            updates&.push(phase)
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            if !last_report || now - last_report >= 5
              step&.notice("Found #{candidates.size} #{@kind.pluralize(candidates.size)} so far")
              last_report = now
            end
          end
          @connection.execute("CLOSE content_cache_ids")
        end
      end

      # Check both directions. An untranslated record, even one outside this
      # batch, can still make a candidate's original ID ambiguous.
      def checked_mappings(ids)
        rows = @connection.select_rows(@fields.where(@key => ids).select(@key, :value).to_sql)
        mappings = {}
        rows
          .group_by(&:first)
          .each do |id, group|
            next unless group.one?
            value = group.first.last
            mappings[id] = value if value.present?
          end
        unique = unique_values(mappings.values)
        mappings.select! { |_, value| unique.include?(value) }
        @ambiguous_mappings += rows.size - mappings.size
        mappings
      end

      def unique_values(values)
        return Set.new if values.empty?

        # Match Discourse's expression index for posts and partial index for
        # topics. Always compare full values, including IDs over 200 characters.
        if @kind == "post"
          scope = @fields.where("left(value, 200) IN (?)", values.map { |value| value[0, 200] })
          scope = scope.where(value: values) if values.any? { |value| value.length >= 200 }
        else
          scope = @fields.where(value: values)
          if values.all? { |value| value.length < 400 }
            scope = scope.where("char_length(value) < 400")
          end
        end
        @connection.select_values(
          scope.group(:value).having("COUNT(*) = 1").select(:value).to_sql,
        ).to_set
      end

      def rows_for(mappings)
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
            LEFT JOIN #{@kind}_localizations loc ON loc.#{@kind}_id = src.id
            #{first_post}
           WHERE src.id IN (#{ids.join(",")}) AND src.deleted_at IS NULL
             AND (src.locale <> '' OR loc.id IS NOT NULL)
        SQL
        rows.group_by { |row| mappings.fetch(row.fetch("record_id")) }
      end
    end
  end
end
