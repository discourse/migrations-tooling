# frozen_string_literal: true

module Migrations
  module Importer
    # Gives every source post the `post_number` it gets in the destination, in
    # one pass over the IntermediateDB, before the first post is copied. A quote
    # may name a post that the copy only reaches much later, so the numbers have
    # to be known up front.
    #
    # Posts are ordered by their source number and ID, then assigned contiguous
    # numbers. Topics that explicitly name an existing destination topic continue
    # after its highest post number; new topics start at one. Missing source
    # numbers sort last.
    class PostNumbering
      TOPIC_BATCH_SIZE = 1_000
      private_constant :TOPIC_BATCH_SIZE

      # Keep the numbers assigned by an earlier run. New source rows
      # are appended after both those assignments and destination posts.
      ASSIGN_SQL = <<~SQL
        WITH topic_mappings AS (
          SELECT original_id, discourse_id FROM mapped.ids WHERE type = ?1
        ),
        reservations AS (
          SELECT m.discourse_id, n.post_number
          FROM mapped.post_numbers n
               JOIN topic_mappings m ON m.original_id = n.topic_original_id
          UNION ALL
          SELECT discourse_id, highest_post_number FROM existing_topic_post_numbers
        ),
        highest AS (
          SELECT discourse_id, MAX(post_number) AS reserved_number
          FROM reservations
          GROUP BY discourse_id
        )
        INSERT INTO mapped.post_numbers (original_id, topic_original_id, post_number)
        SELECT p.original_id, p.topic_id,
               COALESCE(h.reserved_number, 0) + ROW_NUMBER() OVER (
                 PARTITION BY m.discourse_id
                 ORDER BY p.post_number IS NULL, p.post_number, p.original_id
               )
        FROM posts p
             JOIN topic_mappings m ON m.original_id = p.topic_id
             LEFT JOIN highest h ON h.discourse_id = m.discourse_id
        WHERE NOT EXISTS (SELECT 1 FROM mapped.post_numbers n WHERE n.original_id = p.original_id)
      SQL
      private_constant :ASSIGN_SQL

      def initialize(intermediate_db, discourse_db)
        @intermediate_db = intermediate_db
        @discourse_db = discourse_db
      end

      def assign
        store_existing_topic_post_numbers
        @intermediate_db.execute(ASSIGN_SQL, MappingType::TOPICS)

        nil
      end

      private

      def store_existing_topic_post_numbers
        @intermediate_db.execute(<<~SQL)
          CREATE TEMP TABLE IF NOT EXISTS existing_topic_post_numbers (
            discourse_id INTEGER PRIMARY KEY,
            highest_post_number INTEGER NOT NULL
          )
        SQL
        @intermediate_db.execute("DELETE FROM existing_topic_post_numbers")

        sql = <<~SQL
          SELECT DISTINCT m.discourse_id
          FROM posts p
               JOIN mapped.ids m ON m.original_id = p.topic_id AND m.type = ?
          WHERE NOT EXISTS (SELECT 1 FROM mapped.post_numbers n WHERE n.original_id = p.original_id)
        SQL
        @intermediate_db
          .enum_for(:query_column, sql, MappingType::TOPICS)
          .each_slice(TOPIC_BATCH_SIZE) do |discourse_ids|
            placeholders = discourse_ids.each_index.map { |index| "$#{index + 1}" }.join(", ")
            rows = @discourse_db.query_array(<<~SQL, *discourse_ids)
              SELECT topic_id, MAX(post_number)
              FROM posts
              WHERE topic_id IN (#{placeholders})
              GROUP BY topic_id
            SQL

            rows.each do |discourse_id, highest_post_number|
              @intermediate_db.insert(<<~SQL, [discourse_id, highest_post_number])
                INSERT INTO existing_topic_post_numbers (discourse_id, highest_post_number)
                VALUES (?, ?)
              SQL
            end
          end
      end
    end
  end
end
