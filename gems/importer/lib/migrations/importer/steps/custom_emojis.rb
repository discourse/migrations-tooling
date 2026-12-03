# frozen_string_literal: true

module Migrations
  module Importer
    module Steps
      class CustomEmojis < CopyStep
        depends_on :users, :uploads
        column_names %i[name group upload_id user_id created_at updated_at]

        requires_set :existing_names, "SELECT name FROM custom_emojis"
        total_rows_query "SELECT COUNT(*) FROM custom_emojis"
        rows_query <<~SQL, MappingType::UPLOADS, MappingType::USERS, SYSTEM_USER_ID
          SELECT e.name, e."group", e.created_at, upload.discourse_id AS upload_id,
                 COALESCE(owner.discourse_id, ?3) AS user_id
          FROM custom_emojis e
               LEFT JOIN mapped.ids upload ON e.upload_id = upload.original_id AND upload.type = ?1
               LEFT JOIN mapped.ids owner ON e.user_id = owner.original_id AND owner.type = ?2
          ORDER BY e.original_id
        SQL

        private

        def transform_row(row)
          name = row[:name]
          reason =
            if row[:upload_id].nil?
              "upload was not imported"
            elsif name.blank? || Emoji.sanitize_emoji_name(name) != name
              "invalid name"
            elsif row[:group].to_s.length > CustomEmoji::MAX_GROUP_LENGTH
              "group is too long"
            elsif Emoji.exists?(name) || !@existing_names.add?(name)
              "name already exists"
            end

          if reason
            notice("Skipping emoji '#{name}': #{reason}")
            return
          end

          super
        end

        # COPY bypasses CustomEmoji's after_save hook. Record the references on
        # the same connection while this batch is still in its transaction.
        def after_commit_of_inserted_rows(rows)
          names = rows.map { |row| row.fetch(:name) }
          @discourse_db.query_array(<<~SQL, names.to_json).to_a
            INSERT INTO upload_references (upload_id, target_type, target_id, created_at, updated_at)
            SELECT upload_id, 'CustomEmoji', id, created_at, updated_at
            FROM custom_emojis
            WHERE name IN (SELECT json_array_elements_text($1::json))
            ON CONFLICT DO NOTHING
          SQL
        end

        def after(total_rows:)
          Emoji.clear_cache if total_rows.positive?
        end
      end
    end
  end
end
