# frozen_string_literal: true

module Migrations
  module Converters
    module Discourse
      class BadgeGroupings < Conversion::Step
        source do
          # The importer reuses groupings by name. System groupings need a
          # mapping too, since custom badges can refer to them.
          reads_table "badge_groupings"
        end

        processor do
          def process(item)
            IntermediateDB::BadgeGrouping.create(
              original_id: item[:id],
              name: item[:name],
              description: item[:description],
              created_at: item[:created_at],
              position: item[:position],
            )
          end
        end
      end
    end
  end
end
