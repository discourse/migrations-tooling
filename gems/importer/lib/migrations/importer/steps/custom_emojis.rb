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
            elsif !@existing_names.add?(name)
              row[:check_upload_reference] = true
              "name already exists"
            elsif Emoji.exists?(name)
              "name already exists"
            end

          if reason
            notice("Skipping emoji '#{name}': #{reason}")
            return
          end

          super
        end

        # COPY bypasses CustomEmoji's after_save hook. Recheck matching rows
        # on a rerun in case the process stopped after committing the emoji.
        def after_commit_of_inserted_rows(rows)
          ensure_upload_references(rows)
        end

        def after_commit_of_skipped_rows(rows)
          ensure_upload_references(rows.select { |row| row[:check_upload_reference] })
        end

        def ensure_upload_references(rows)
          return if rows.empty?
          uploads = rows.map { |row| row.slice(:name, :upload_id) }
          @discourse_db.query_array(<<~SQL, uploads.to_json).to_a
            INSERT INTO upload_references (upload_id, target_type, target_id, created_at, updated_at)
            SELECT upload_id, 'CustomEmoji', id, created_at, updated_at
            FROM custom_emojis
            WHERE (name, upload_id) IN (
              SELECT name, upload_id FROM json_to_recordset($1::json) AS source(name text, upload_id integer)
            )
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
