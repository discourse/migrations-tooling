# frozen_string_literal: true

require_relative "backup_rows"
require_relative "urls"
require_relative "progress"

module BulkImport
  class ContentCache
    autoload :Store, File.expand_path("store.rb", __dir__)

    PORTABLE_TAGS = %w[
      p
      br
      hr
      strong
      em
      s
      del
      ul
      ol
      li
      blockquote
      pre
      code
      a
      h1
      h2
      h3
      h4
      h5
      h6
    ].freeze
    PORTABLE_ATTRIBUTES = %w[href title rel target start].freeze
    # Site-specific values would prevent reuse across otherwise identical sites.
    SITE_SPECIFIC_SETTINGS = %w[
      api_key_last_used_epoch
      notification_email
      push_api_secret_key
      s3_cdn_url
      s3_upload_bucket
      vapid_base_url
      vapid_private_key
      vapid_public_key
      vapid_public_key_bytes
    ].freeze
    BACKUP_TABLES = %w[
      posts
      topics
      post_localizations
      topic_localizations
      post_custom_fields
      topic_custom_fields
      user_custom_fields
    ].freeze
    BATCH_SIZE = 1000

    def initialize(progress: nil)
      @progress_output = progress
    end

    def validate_import!(path)
      Store.read(path)
    end

    def export(path, from_backup: false)
      initialize_export
      metadata = { "exported_at" => Time.now.utc.iso8601 }
      if from_backup
        # The running application knows only the restored site's URLs and renderer.
        metadata.merge!("translations_only" => true, "urls" => {})
        validate_backup!
        with_backup_schema { export_records(path, metadata, from_backup: true) }
      else
        metadata.merge!("urls" => url_bases, "renderer" => renderer)
        export_records(path, metadata, from_backup: false)
      end
      @counts
    end

    def restore_from_backup(dry_run: false)
      initialize_export
      validate_backup!
      @urls = Urls.new({}, url_bases)
      @renderer_matches = false
      with_import(dry_run:) do
        each_model(dry_run ? "Previewing" : "Restoring") do |model, step|
          restore_backup_records(model, step, dry_run:)
        end
      end
      @counts
    end

    def stats(path)
      Store.read(path) { |store| store.translation_counts }
    end

    def import(path, dry_run: false)
      @counts = Hash.new(0)
      Store.read(path) do |store, metadata|
        @urls = Urls.new(metadata.fetch("urls"), url_bases)
        @renderer_matches =
          !metadata["translations_only"] && Discourse.git_version != "unknown" &&
            metadata.fetch("renderer") == renderer

        @counts.merge!(store.translation_counts) if dry_run
        with_import(dry_run:) { import_records(store, metadata, dry_run:) }
      end
      @counts
    end

    def with_automatic_translation_disabled
      name = :ai_translation_enabled
      return yield unless SiteSetting.respond_to?(name) && SiteSetting.ai_translation_enabled
      if SiteSetting.shadowed_settings.include?(name)
        raise ArgumentError,
              "Cannot temporarily disable ai_translation_enabled because it is globally enforced"
      end

      # The normal enable callback would populate an empty translation backfill date.
      # The provider still notifies other processes when the setting changes.
      provider = SiteSetting.provider
      original = provider.find(name)&.value
      begin
        provider.save(name, "f", SiteSetting.types[:bool])
        SiteSetting.refresh!(refresh_theme_site_settings: false)
        raise "Could not disable ai_translation_enabled" if SiteSetting.ai_translation_enabled

        yield
      ensure
        if original.nil?
          provider.destroy(name)
        else
          provider.save(name, original, SiteSetting.types[:bool])
        end
        SiteSetting.refresh!(refresh_theme_site_settings: false)
      end
    end

    private

    def each_model(action)
      Progress.report(@progress_output) do |reporter|
        [Post, Topic].each do |model|
          step = reporter&.start_step("#{action} #{model.table_name}")
          begin
            yield model, step
          ensure
            step&.finish
          end
        end
      end
    end

    def initialize_export
      @counts = Hash.new(0)
      @counts[:exported_post_translations] = 0
      @counts[:exported_topic_translations] = 0
      @localizer_import_ids = nil
    end

    def with_import(dry_run:, &block)
      @localizer_ids = {}
      if dry_run
        @counts[:would_restore_post_translations] = 0
        @counts[:would_restore_topic_translations] = 0
        @counts[:would_restore_locales] = 0
        with_read_only_transaction(&block)
      else
        with_automatic_translation_disabled(&block)
      end
    end

    def with_read_only_transaction
      result = nil
      ActiveRecord::Base.uncached do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection = ActiveRecord::Base.connection
          connection.execute("SET TRANSACTION READ ONLY")
          result = yield connection
          # Restore transaction settings even inside a savepoint.
          raise ActiveRecord::Rollback
        end
      end
      result
    end

    def validate_backup!
      tables =
        ActiveRecord::Base.connection.select_values(
          "SELECT tablename FROM pg_catalog.pg_tables WHERE schemaname = 'backup'",
        )
      missing = BACKUP_TABLES - tables
      if missing.any?
        raise ArgumentError, "Missing tables in the backup schema: #{missing.join(", ")}"
      end
    end

    def with_backup_schema
      with_read_only_transaction do |connection|
        # Never fall back to public for a missing table or association.
        connection.execute("SET LOCAL search_path TO backup, pg_temp")
        yield
      end
    end

    # Materialize a batch of plain values before leaving the read-only schema.
    # No association can lazily load from the destination while reading the source.
    def restore_backup_records(model, step, dry_run:)
      kind = model.model_name.singular
      destination = mapped_fields(model, :value, "#{kind}_id").to_h
      source_ids = with_backup_schema { mapped_fields(model, :id) }
      @counts[:"unmatched_#{kind}_translations"] = 0 if dry_run
      progress = step&.begin_progress(max_progress: source_ids.size)
      source_ids.each_slice(BATCH_SIZE) do |ids|
        entries =
          with_backup_schema do
            batch = {}
            rows = BackupRows.new(model).for_ids(ids)
            each_backup_entry(model, rows) do |original_id, hash, payload|
              if dry_run
                @counts[:"unmatched_#{kind}_translations"] += payload.fetch("translations").size
              end
              if (id = destination[original_id])
                batch[id] = [hash, payload]
              end
            end
            batch
          end

        import_scope(model, dry_run:)
          .where(id: entries.keys)
          .each do |record|
            hash, payload = entries.fetch(record.id)
            payload = nil unless source_hash(record) == hash
            apply_match(record, hash, payload, dry_run:) do
              restore_translations(record, payload, dry_run:)
            end
          end
        progress&.update(increment_by: ids.size)
      end
    end

    def import_records(store, metadata, dry_run:)
      excerpts = {}
      each_model(dry_run ? "Previewing" : "Importing") do |model, step|
        each_matching(store, model, step, dry_run:, excerpts:) do |record, payload|
          if model == Post && !metadata["translations_only"]
            if dry_run
              preview_excerpt(record, payload, excerpts) if record.is_first_post?
            else
              restore_cooked(record, payload)
            end
          end
          restore_translations(record, payload, dry_run:)
        end
      end
    end

    def restore_translations(record, payload, dry_run:)
      payload
        .fetch("translations")
        .each do |translation|
          if record.is_a?(Post)
            restore_post_translation(record, translation, payload["context"], dry_run:)
          else
            restore_topic_translation(record, translation, dry_run:)
          end
        end
    end

    def export_records(path, metadata, from_backup:)
      Store.write(path, metadata) do |store|
        each_model("Exporting") do |model, step|
          kind = model.model_name.singular
          step&.notice("Checking import IDs")
          write =
            lambda do |original_id, hash, payload|
              store.put(kind, original_id, hash, payload)
              @counts[:"exported_#{kind}s"] += 1
            end

          if from_backup
            each_backup_entry(model, BackupRows.new(model).stream(step), &write)
          else
            scope =
              (
                if model == Post
                  Post.includes(:user, :uploads, localizations: :uploads)
                else
                  Topic.includes(:localizations, :first_post)
                end
              )
            each_mapped(scope, step:) do |record, original_id|
              write.call(original_id, source_hash(record), export_payload(record))
            end
          end
        end
        @progress_output&.puts("Indexing export...")
      end
    end

    # Group across cursor fetches, since a record's locales can span two batches.
    def each_backup_entry(model, rows)
      post = model == Post
      ambiguous = :"ambiguous_#{model.model_name.singular}_mappings"
      @counts[ambiguous] = 0 unless @counts.key?(ambiguous)
      rows
        .chunk { |row| row.fetch("record_id") }
        .each do |_id, group|
          source = group.first
          unless source["original_id"]
            @counts[ambiguous] += group.size
            next
          end

          translations =
            group.filter_map do |row|
              next if row["locale"].nil?
              if post && row["post_version"] != source["version"]
                @counts[:stale_translations] += 1
                next
              end
              translation_attributes(row, post:)
            end
          locale = source["source_locale"]
          next if translations.empty? && locale.blank?

          hash =
            if post
              digest(source["source_raw"])
            else
              digest(source["source_title"], source["source_excerpt"], source["source_raw"])
            end
          yield source["original_id"], hash, { "locale" => locale, "translations" => translations }
        end
    end

    def export_payload(record)
      post = record.is_a?(Post)
      translations =
        record.localizations.filter_map do |localization|
          if post && localization.post_version != record.version
            @counts[:stale_translations] += 1
            next
          end
          attributes = translation_attributes(localization.attributes, post:)
          next unless attributes

          if post
            attributes["cooked"] = localization.cooked
            attributes["uploads"] = upload_dependencies(localization)
          end
          attributes
        end

      payload = { "locale" => record.locale, "translations" => translations }
      if post
        payload.merge!(
          "cooked" => record.cooked,
          "baked_version" => record.baked_version,
          "context" => cooking_context(record),
          "uploads" => upload_dependencies(record),
        )
      end
      payload
    end

    def digest(*values)
      Digest::SHA256.hexdigest(JSON.generate(values))
    end

    def source_hash(record)
      record.is_a?(Post) ? digest(record.raw) : topic_hash(record)
    end

    def import_scope(model, dry_run:)
      scope = model == Topic ? Topic.includes(:first_post) : Post.all
      dry_run ? scope.includes(:localizations) : scope
    end

    def each_matching(store, model, step, dry_run:, excerpts:)
      kind = model.model_name.singular
      if dry_run
        @counts[:"unmatched_#{kind}_translations"] = @counts.fetch(:"exported_#{kind}_translations")
      end
      each_mapped(import_scope(model, dry_run:), step:) do |record, original_id|
        # Importing cached first posts refreshes the excerpt before topic matching.
        record.excerpt = excerpts[record.id] if dry_run && model == Topic &&
          excerpts.key?(record.id)
        hash = source_hash(record)
        payload = store.get(kind, original_id, hash)
        apply_match(record, hash, payload, dry_run:) { yield record, payload }
      end
    end

    def apply_match(record, hash, payload, dry_run:)
      kind = record.class.model_name.singular
      unless payload && compatible_locale?(record, payload)
        @counts[:"#{kind}_misses"] += 1 unless dry_run
        return
      end

      if dry_run
        @counts[:"unmatched_#{kind}_translations"] -= payload.fetch("translations").size
        restore_locale(record, payload, dry_run: true)
        return yield
      end

      if record.is_a?(Topic) && payload.fetch("translations").empty? && payload["locale"].blank?
        return
      end

      record.with_lock do
        unless source_hash(record) == hash && compatible_locale?(record, payload)
          @counts[:"#{kind}_misses"] += 1
          next
        end

        restore_locale(record, payload, dry_run: false)
        yield
      end
    end

    def field_model_for(model)
      model == Post ? PostCustomField : TopicCustomField
    end

    # Check uniqueness in both directions once across all mappings, before batching.
    def mapped_fields(model, *columns)
      name = model.model_name.singular
      foreign_key = "#{name}_id"
      fields = field_model_for(model).where(name: "import_id")
      valid_values = fields.group(:value).having("COUNT(*) = 1").select(:value)
      valid_ids = fields.group(foreign_key).having("COUNT(*) = 1").select(foreign_key)
      mappings =
        fields
          .where(:value => valid_values, foreign_key => valid_ids)
          .where("btrim(value) <> ''")
          .pluck(*columns)
      @counts[:"ambiguous_#{name}_mappings"] += fields.count - mappings.size
      mappings
    end

    def each_mapped(scope, step:, &block)
      field_ids = mapped_fields(scope.model, :id)
      progress = step&.begin_progress(max_progress: field_ids.size)
      field_ids.each_slice(BATCH_SIZE) do |ids|
        each_in_batch(scope, ids, &block)
        progress&.update(increment_by: ids.size)
      end
    end

    def each_in_batch(scope, ids)
      name = scope.model.model_name.singular
      mappings = field_model_for(scope.model).where(id: ids).pluck("#{name}_id", :value).to_h
      scope.where(id: mappings.keys).each { |record| yield record, mappings.fetch(record.id) }
    end

    def url_bases
      {
        "site" => Discourse.base_url,
        "cdn" => Discourse.asset_host.presence,
        "uploads" => Discourse.store.absolute_base_url,
        "upload_cdn" => SiteSetting.Upload.s3_cdn_url.presence,
        "relative_uploads" => (Discourse.store.relative_base_url unless Discourse.store.external?),
      }.tap do |bases|
        bases.to_a.each do |role, base|
          bases["#{role}_schemeless"] = base.sub(/\Ahttps?:/, "") if base&.match?(%r{\Ahttps?://})
          # External stores report a protocol-relative base.
          bases["#{role}_https"] = "https:#{base}" if base&.start_with?("//")
        end
      end
    end

    def renderer
      settings =
        SiteSetting
          .all_settings(include_hidden: true)
          .filter_map do |setting|
            name = setting[:setting].to_s
            next if name.start_with?("ai_", "content_localization_", "discourse_ai_")
            next if SITE_SPECIFIC_SETTINGS.include?(name)
            [name, setting[:value]]
          end
          .sort_by(&:first)
      digest(
        Discourse.git_version,
        Post::BAKED_VERSION,
        settings,
        Discourse.plugins.map { |plugin| [plugin.name, plugin.metadata.version] }.sort,
      )
    end

    def cooking_context(post)
      [post.cook_method, post.post_type, post.omit_nofollow?]
    end

    def topic_hash(topic)
      digest(topic.title, topic.excerpt, topic.first_post&.raw)
    end

    def compatible_locale?(record, payload)
      record.locale.blank? || record.locale == payload["locale"]
    end

    def restore_locale(record, payload, dry_run:)
      return unless record.locale.blank? && payload["locale"].present?

      if dry_run
        @counts[:would_restore_locales] += 1
      else
        record.update_column(:locale, payload["locale"])
        @counts[:restored_locales] += 1
      end
    end

    def translation_attributes(localization, post:)
      user_id = localization["localizer_user_id"]
      attribution =
        if user_id == Discourse::SYSTEM_USER_ID
          { "system" => true }
        else
          original_id = localizer_import_id(user_id)
          { "original_id" => original_id } if original_id
        end
      unless attribution
        @counts[:unmapped_localizers] += 1
        return
      end
      if post
        @counts[:exported_post_translations] += 1
      else
        @counts[:exported_topic_translations] += 1
      end
      attributes = localization.slice("locale", "raw", "title", "excerpt")
      # JSON would serialize the times with `to_s`, which drops the fractional seconds.
      %w[created_at updated_at].each do |field|
        attributes[field] = localization[field]&.utc&.iso8601(6)
      end
      attributes.merge("localizer" => attribution)
    end

    # System-only exports never need user mappings. Otherwise check the
    # translators together, including conflicts with non-translating users.
    def localizer_import_id(user_id)
      @localizer_import_ids ||= load_localizer_import_ids
      @localizer_import_ids[user_id]
    end

    def load_localizer_import_ids
      ids =
        PostLocalization.distinct.pluck(:localizer_user_id) |
          TopicLocalization.distinct.pluck(:localizer_user_id)
      ids.delete(Discourse::SYSTEM_USER_ID)
      fields = UserCustomField.where(name: "import_id")
      mappings =
        fields
          .where(user_id: ids)
          .group(:user_id)
          .having("COUNT(*) = 1")
          .pluck(:user_id, Arel.sql("MIN(value)"))
          .to_h
      unique =
        fields
          .where(value: mappings.values)
          .group(:value)
          .having("COUNT(*) = 1")
          .pluck(:value)
          .to_set
      mappings.select { |_id, value| value.present? && unique.include?(value) }
    end

    def localizer_id(translation)
      attribution = translation.fetch("localizer")
      return Discourse::SYSTEM_USER_ID if attribution["system"]

      original_id = attribution.fetch("original_id")
      return if original_id.blank?
      return @localizer_ids[original_id] if @localizer_ids.key?(original_id)

      ids = UserCustomField.where(name: "import_id", value: original_id).pluck(:user_id)
      @localizer_ids[original_id] = (ids.first if ids.one? && User.exists?(ids.first))
    end

    def rewrite_field(payload, field, format)
      text = payload[field]
      return text unless text
      rewritten = @urls.public_send(format, text)
      @counts[:rewritten_fields] += 1 if rewritten != text
      rewritten
    end

    def upload_dependencies(record)
      record.uploads.to_h { |upload| [upload.sha1, upload.url] }
    end

    def uploads_match?(dependencies)
      return true if dependencies.empty?
      destination = Upload.where(sha1: dependencies.keys).pluck(:sha1, :url).to_h
      dependencies.all? { |sha1, url| destination[sha1] == @urls.url(url) }
    end

    def portable_html?(html)
      return false if html.blank?
      Nokogiri::HTML5
        .fragment(html)
        .css("*")
        .all? do |node|
          PORTABLE_TAGS.include?(node.name) &&
            node.attribute_nodes.all? { |attribute| PORTABLE_ATTRIBUTES.include?(attribute.name) }
        end
    end

    def reusable_cooked(post, payload)
      if @renderer_matches && payload["baked_version"] == Post::BAKED_VERSION &&
           payload["context"] == cooking_context(post) && portable_html?(payload["cooked"]) &&
           uploads_match?(payload.fetch("uploads"))
        rewrite_field(payload, "cooked", :html)
      end
    end

    def preview_excerpt(post, payload, excerpts)
      return if post.baked_version == Post::BAKED_VERSION

      if (cooked = reusable_cooked(post, payload))
        post.cooked = cooked
        excerpts[post.topic_id] = post.hidden? ? nil : post.excerpt_for_topic
      else
        @counts[:first_posts_needing_rebake] += 1
      end
    rescue Urls::Unresolved
      # Real imports also leave the original excerpt alone for unresolved URLs.
    end

    def restore_cooked(post, payload)
      if post.baked_version == Post::BAKED_VERSION && post.cooked.present?
        @counts[:already_cooked] += 1
        return
      end

      if (cooked = reusable_cooked(post, payload))
        post.update_columns(cooked:, baked_version: Post::BAKED_VERSION, baked_at: Time.zone.now)
        post.link_post_uploads
        TopicLink.extract_from(post)
        QuotedPost.extract_from(post)
        post.sync_first_post_caches
        @counts[:cooked_hits] += 1
      else
        @counts[:cooked_misses] += 1
        # Topic translation matching needs the final source excerpt, even when
        # the remaining uncooked posts will be rebaked by the import runbook.
        if post.is_first_post? && post.baked_version != Post::BAKED_VERSION
          Jobs::ProcessPost.new.execute(
            post_id: post.id,
            cook: true,
            bypass_bump: true,
            skip_pull_hotlinked_images: true,
          )
          post.reload.sync_first_post_caches
          TopicLink.extract_from(post)
          QuotedPost.extract_from(post)
        end
      end
    rescue Urls::Unresolved
      @counts[:unresolved_urls] += 1
    end

    def restore_post_translation(post, translation, context, dry_run:)
      existing = post.localizations.find { |row| row.locale == translation.fetch("locale") }
      return @counts[:existing_translations] += 1 if existing &&
        existing.post_version == post.version
      user_id = localizer_id(translation)
      return @counts[:unmapped_localizers] += 1 unless user_id
      raw = rewrite_field(translation, "raw", :raw)
      missing_upload =
        raw
          .scan(%r{upload://[^\s\)\]"<>]+})
          .any? do |url|
            sha1 = Upload.sha1_from_short_url(url)
            !sha1 || !Upload.exists?(sha1:)
          end
      return @counts[:missing_uploads] += 1 if missing_upload

      cooked =
        if @renderer_matches && context == cooking_context(post) &&
             portable_html?(translation.fetch("cooked")) &&
             uploads_match?(translation.fetch("uploads"))
          rewrite_field(translation, "cooked", :html)
        elsif !dry_run
          post.cook_localization(raw, user_id)
        end
      return @counts[:would_restore_post_translations] += 1 if dry_run

      localization = existing || post.localizations.build(locale: translation.fetch("locale"))
      localization.update!(
        raw:,
        cooked:,
        post_version: post.version,
        localizer_user_id: user_id,
        created_at: translation["created_at"],
        updated_at: translation["updated_at"],
      )
      processor = LocalizedCookedPostProcessor.new(localization, post, {})
      processor.post_process
      processed = processor.html.to_s.strip
      localization.update_column(:cooked, processed) if processed.present?
      @counts[:restored_post_translations] += 1
    rescue Urls::Unresolved
      @counts[:unresolved_urls] += 1
    end

    def restore_topic_translation(topic, translation, dry_run:)
      if topic.localizations.any? { |row| row.locale == translation.fetch("locale") }
        @counts[:existing_translations] += 1
        return
      end
      user_id = localizer_id(translation)
      return @counts[:unmapped_localizers] += 1 unless user_id
      excerpt = rewrite_field(translation, "excerpt", :html)
      return @counts[:would_restore_topic_translations] += 1 if dry_run

      title = translation.fetch("title")
      localization =
        TopicLocalization.create!(
          topic_id: topic.id,
          locale: translation.fetch("locale"),
          title:,
          fancy_title: Topic.fancy_title(title),
          excerpt:,
          localizer_user_id: user_id,
          created_at: translation["created_at"],
          updated_at: translation["updated_at"],
        )
      first_translation = topic.first_post&.localizations&.find_by(locale: localization.locale)
      localization.update_excerpt(cooked: first_translation.cooked) if first_translation
      @counts[:restored_topic_translations] += 1
    rescue Urls::Unresolved
      @counts[:unresolved_urls] += 1
    end
  end
end
