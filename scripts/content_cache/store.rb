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

      def self.write(path, metadata)
        # Keep the last complete export if the process is interrupted.
        Tempfile.create("content-cache", File.dirname(path)) do |file|
          file.close
          SQLite3::Database.open(file.path) do |db|
            db.transaction do
              db.execute("CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
              db.execute(<<~SQL)
                CREATE TABLE entries (
                  kind TEXT NOT NULL,
                  original_id TEXT NOT NULL,
                  source_hash TEXT NOT NULL,
                  payload TEXT NOT NULL,
                  PRIMARY KEY (kind, original_id, source_hash)
                ) WITHOUT ROWID
              SQL
              metadata
                .merge("format_version" => FORMAT_VERSION)
                .each do |key, value|
                  db.execute("INSERT INTO metadata VALUES (?, ?)", [key, JSON.generate(value)])
                end
              yield new(db)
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

      def initialize(db)
        @db = db
      end

      def translation_counts
        counts = @db.execute(<<~SQL).to_h
          SELECT kind, SUM(json_array_length(payload, '$.translations'))
          FROM entries
          GROUP BY kind
        SQL
        {
          exported_post_translations: counts.fetch("post", 0),
          exported_topic_translations: counts.fetch("topic", 0),
        }
      end

      def put(kind, original_id, source_hash, payload)
        @db.execute(
          "INSERT INTO entries VALUES (?, ?, ?, ?)",
          [kind, original_id, source_hash, JSON.generate(payload)],
        )
      end

      def get(kind, original_id, source_hash)
        payload =
          @db.get_first_value(
            "SELECT payload FROM entries WHERE kind = ? AND original_id = ? AND source_hash = ?",
            [kind, original_id, source_hash],
          )
        JSON.parse(payload) if payload
      end
    end
  end
end
