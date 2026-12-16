# frozen_string_literal: true

module BulkImport
  class ContentCache
    # Look up only the requested keys, but validate both directions against
    # all import_id fields. An untranslated record can still cause a conflict.
    class ImportIds
      attr_reader :ambiguous_mappings

      def initialize(model)
        @key = "#{model.model_name.singular}_id"
        @fields = (model == Post ? PostCustomField : TopicCustomField).where(name: "import_id")
        @ambiguous_mappings = 0
      end

      def for_records(ids)
        unique_pairs(@key, :value, ids)
      end

      def for_original_ids(values)
        unique_pairs(:value, @key, values).invert
      end

      private

      def unique_pairs(from, to, keys)
        return {} if keys.empty?

        connection = ActiveRecord::Base.connection
        rows = connection.select_rows(lookup(from, keys).select(from, to).to_sql)
        pairs = {}
        rows
          .group_by(&:first)
          .each do |key, group|
            next unless group.one?
            value = group.first.last
            pairs[key] = value if key.present? && value.present?
          end
        if pairs.any?
          unique = lookup(to, pairs.values).group(to).having("COUNT(*) = 1").select(to)
          valid = connection.select_values(unique.to_sql).to_set
          pairs.select! { |_, value| valid.include?(value) }
        end
        @ambiguous_mappings += rows.size - pairs.size
        pairs
      end

      def lookup(column, keys)
        return @fields.where(column => keys) unless column == :value

        # Use the expression index for posts and partial index for topics.
        # Shorter post IDs match their prefix exactly.
        if @key == "post_id"
          scope = @fields.where("left(value, 200) IN (?)", keys.map { |value| value[0, 200] })
          scope = scope.where(value: keys) if keys.any? { |value| value.length >= 200 }
        else
          scope = @fields.where(value: keys)
          if keys.all? { |value| value.length < 400 }
            scope = scope.where("char_length(value) < 400")
          end
        end
        scope
      end
    end
  end
end
