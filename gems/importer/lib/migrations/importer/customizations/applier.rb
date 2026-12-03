# frozen_string_literal: true

module Migrations
  module Importer
    module Customizations
      # Applies the items of a bundle meant for one target. Every item compares
      # first and only writes what differs, so running it again after each test
      # migration is safe.
      class Applier
        def initialize(
          bundle_path:,
          target:,
          matcher:,
          dry_run: false,
          secrets: Secrets.new,
          output: $stdout
        )
          if Plan::APPLY_TARGETS.exclude?(target)
            raise Error, "target must be one of #{Plan::APPLY_TARGETS.join(", ")}"
          end

          @bundle_path = bundle_path
          @target = target
          @matcher = matcher
          @dry_run = dry_run
          @secrets = secrets
          @output = output
          @report = Report.new(output:)
        end

        # @return [Report]
        def run
          Bundle::Reader.open(@bundle_path) do |bundle|
            @output.puts "Dry run: nothing will be changed." if @dry_run
            setup(bundle)

            run_section("themes") { |entry| @themes.apply_code(entry) }
            run_section("color_schemes") { |entry| @color_schemes.call(entry) }
            run_section("themes", label: "theme settings") do |entry|
              @themes.apply_relations(entry)
            end
            settings = section_entries("site_settings")
            references, ordinary =
              settings.partition do |entry|
                value = entry["value"]
                value.is_a?(Hash) && (value.key?("groups") || value.key?("categories"))
              end
            pending_settings = apply_site_settings(ordinary)
            run_section("groups") { |entry| @groups.call(entry) }
            categories =
              section_entries("categories").sort_by do |entry|
                keys = entry["match"]
                keys.is_a?(Hash) ? keys["slug_path"].to_s.count("/") : 0
              end
            run_section("categories", categories) { |entry| @categories.call(entry) }
            pending_settings.concat(apply_site_settings(references))
            apply_site_settings(pending_settings, last_try: true)
            run_section("translation_overrides") { |entry| @translation_overrides.call(entry) }
            # Last, so template permalinks find categories created above.
            run_section("permalinks") { |entry| @permalinks.call(entry) }
          end

          @report.print_summary
          @report
        end

        private

        def setup(bundle)
          @items = bundle.manifest["items"]
          raise Error, "manifest has no items" unless @items.is_a?(Hash)

          lookup = Apply::Lookup.new(@matcher, dry_run: @dry_run)
          values = Apply::Values.new(Apply::Uploads.new(bundle, dry_run: @dry_run), lookup)

          @color_schemes = Apply::ColorSchemes.new(lookup, dry_run: @dry_run)
          @themes = Apply::Themes.new(bundle, values, lookup, dry_run: @dry_run)
          @site_settings = Apply::SiteSettings.new(values, @secrets, dry_run: @dry_run)
          @groups = Apply::Groups.new(values, @matcher, target: @target, dry_run: @dry_run)
          @categories = Apply::Categories.new(values, @matcher, target: @target, dry_run: @dry_run)
          @translation_overrides = Apply::TranslationOverrides.new(dry_run: @dry_run)
          @permalinks = Apply::Permalinks.new(@matcher, lookup, target: @target, dry_run: @dry_run)
        end

        def apply_site_settings(entries, last_try: false)
          retries = []
          entries.each do |entry|
            apply_item("site_settings", "site_settings", entry) do
              @site_settings.call(entry, last_try:)
            end
          rescue Apply::RetryLater
            retries << entry
          end
          retries
        end

        def section_entries(section)
          entries = @items[section]
          return [] if entries.nil?
          raise Error, "manifest section #{section} must be a list" unless entries.is_a?(Array)
          entries.select { |entry| entry.is_a?(Hash) && entry["target"] == @target }
        end

        def run_section(section, entries = section_entries(section), label: section)
          entries.each { |entry| apply_item(section, label, entry) { yield entry } }
        end

        def apply_item(section, label, entry)
          @report.item(label, Labels.for(section, entry)) do
            # A savepoint per item: a failed statement must not abort the
            # surrounding transaction, and an item is never half applied.
            ::ActiveRecord::Base.transaction(requires_new: true) { yield }
          rescue Apply::PendingDependency => e
            [:changed, e.message]
          end
        end
      end
    end
  end
end
