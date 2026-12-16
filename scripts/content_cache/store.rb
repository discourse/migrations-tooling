# frozen_string_literal: true

require "tempfile"

begin
  require "sqlite3"
rescue LoadError
  abort "Enable the generic_import bundle group and run bundle install to use the content cache."
end

module BulkImport
  class ContentCache
    class Store
      FORMAT_VERSION = 1
      # Keep four binds per row under even SQLite's older 999-variable limit.
      INSERT_ROWS = 200
      INSERT_SQL = "INSERT INTO entries VALUES " + (["(?, ?, ?, ?)"] * INSERT_ROWS).join(",")

      def self.write(path, metadata)
        # Keep the last complete export if the process is interrupted.
        Tempfile.create("content-cache", File.dirname(path)) do |file|
          file.close
          SQLite3::Database.open(file.path) do |db|
            # A failed export discards this private file. Only the complete,
            # committed database replaces the previous export.
            db.execute("PRAGMA journal_mode = OFF")
            db.execute("PRAGMA cache_size = -16384")
            db.transaction do
              db.execute("CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
              db.execute(<<~SQL)
                CREATE TABLE entries (
                  kind TEXT NOT NULL,
                  original_id TEXT NOT NULL,
                  source_hash TEXT NOT NULL,
                  payload TEXT NOT NULL
                )
              SQL
              metadata
                .merge("format_version" => FORMAT_VERSION)
                .each do |key, value|
                  db.execute("INSERT INTO metadata VALUES (?, ?)", [key, JSON.generate(value)])
                end
              db.prepare(INSERT_SQL) do |insert|
                store = new(db, insert)
                yield store
                store.flush
              end
              # Append sequentially, then build the lookup index in one pass.
              db.execute(
                "CREATE UNIQUE INDEX entries_key ON entries(kind, original_id, source_hash)",
              )
            end
          end
          File.rename(file.path, path)
        end
      end

      def self.read(path)
        raise ArgumentError, "Content cache not found: #{path}" unless File.file?(path)

        SQLite3::Database.open(path, readonly: true) do |db|
          metadata =
            db
              .execute("SELECT key, value FROM metadata")
              .to_h { |key, value| [key, JSON.parse(value)] }
          valid_renderer = metadata["translations_only"] == true || metadata["renderer"].present?
          unless metadata["format_version"] == FORMAT_VERSION && metadata["urls"].is_a?(Hash) &&
                   valid_renderer
            raise ArgumentError, "Unsupported content cache format"
          end
          db.execute("SELECT kind, original_id, source_hash, payload FROM entries LIMIT 0")
          yield new(db), metadata if block_given?
        end
      end

      def initialize(db, insert = nil)
        @db = db
        @insert = insert
        @pending = []
      end

      # Keep only integer IDs in a temporary B-tree, never in the published file.
      # A translated record can occur once per language.
      class Candidates
        INSERT = "INSERT OR IGNORE INTO candidates SELECT value FROM json_each(?)"

        attr_reader :size

        def initialize(db, insert)
          @db = db
          @insert = insert
          @size = 0
        end

        def add(ids)
          # Bind the whole cursor batch without hitting SQLite's variable limit.
          @insert.execute(JSON.generate(ids))
          @size += @db.changes
        end

        def each_batch
          @db.query("SELECT id FROM candidates ORDER BY id") do |rows|
            rows.each_slice(BATCH_SIZE) { |batch| yield batch.map!(&:first) }
          end
        end
      end

      def with_candidates
        @db.execute("CREATE TEMP TABLE candidates (id INTEGER PRIMARY KEY)")
        @db.prepare(Candidates::INSERT) { |insert| yield Candidates.new(@db, insert) }
        @db.execute("DROP TABLE temp.candidates")
      end

      def translation_counts
        {
          exported_post_translations: totals("post").last,
          exported_topic_translations: totals("topic").last,
        }
      end

      # Count records for progress separately from the number of translations.
      def totals(kind)
        @db.get_first_row(<<~SQL, [kind])
          SELECT COUNT(*), COALESCE(SUM(n), 0)
          FROM (SELECT json_array_length(payload, '$.translations') AS n FROM entries WHERE kind = ?)
          WHERE n > 0
        SQL
      end

      # Older files also contain entries with only a locale or cooked HTML.
      def each_translated_batch(kind)
        sql = <<~SQL
          SELECT original_id, source_hash, payload FROM entries
          WHERE kind = ? AND json_array_length(payload, '$.translations') > 0
        SQL
        @db.query(sql, [kind]) do |rows|
          rows.each_slice(BATCH_SIZE) do |batch|
            yield batch.to_h { |id, hash, payload| [[id, hash], JSON.parse(payload)] }
          end
        end
      end

      def put(kind, original_id, source_hash, payload)
        @pending.push(kind, original_id, source_hash, JSON.generate(payload))
        flush if @pending.size == INSERT_ROWS * 4
      end

      def flush
        return if @pending.empty?

        if @pending.size == INSERT_ROWS * 4
          @insert.execute(@pending)
        else
          placeholders = (["(?, ?, ?, ?)"] * (@pending.size / 4)).join(",")
          @db.execute("INSERT INTO entries VALUES #{placeholders}", @pending)
        end
        @pending.clear
      end
    end
  end
end
