# frozen_string_literal: true

module Migrations
  module Importer
    module Steps
      class SuspensionHistories < CopyStep
        depends_on :users
        table_name :user_histories
        column_names %i[
                       action
                       target_user_id
                       acting_user_id
                       details
                       expires_at
                       created_at
                       updated_at
                     ]

        requires_set :existing_suspensions, <<~SQL
          SELECT target_user_id, created_at AT TIME ZONE 'UTC'
          FROM user_histories
          WHERE action = #{UserHistory.actions[:suspend_user]}
        SQL

        total_rows_query <<~SQL, MappingType::USERS
          SELECT COUNT(*)
          FROM user_suspensions s
               JOIN mapped.ids target ON target.original_id = s.user_id AND target.type = ?
        SQL

        rows_query <<~SQL, MappingType::USERS, SYSTEM_USER_ID
          SELECT target.discourse_id AS target_user_id,
                 COALESCE(actor.discourse_id, ?2) AS acting_user_id,
                 s.reason AS details, s.suspended_at AS created_at, s.suspended_till AS expires_at
          FROM user_suspensions s
               JOIN mapped.ids target ON target.original_id = s.user_id AND target.type = ?1
               LEFT JOIN mapped.ids actor ON actor.original_id = s.suspended_by_id AND actor.type = ?1
          ORDER BY s.user_id, s.suspended_at
        SQL

        private

        def transform_row(row)
          suspended_at = DateTime.parse(row[:created_at]).to_time.utc.round(6)
          return unless @existing_suspensions.add?(row[:target_user_id], suspended_at)

          row[:created_at] = suspended_at.iso8601(6)
          row[:action] = UserHistory.actions[:suspend_user]
          super
        end
      end
    end
  end
end
