# frozen_string_literal: true

sqlite_available =
  begin
    require "sqlite3"
    true
  rescue LoadError
    false
  end

require_relative "../../scripts/content_cache/transfer"

RSpec.describe BulkImport::ContentCache do
  fab!(:post) { Fabricate(:post, raw: "A paragraph with **bold** text.") }

  around do |example|
    Dir.mktmpdir do |directory|
      @cache_path = File.join(directory, "cache.db")
      example.run
    end
  end

  before do
    SiteSetting.content_localization_enabled = true
    post.update_columns(
      locale: "en",
      cooked: "<p>A paragraph with <strong>bold</strong> text.</p>",
      baked_version: Post::BAKED_VERSION,
    )
    post.sync_first_post_caches
    PostCustomField.create!(post:, name: "import_id", value: "post-1")
    TopicCustomField.create!(topic: post.topic, name: "import_id", value: "topic-1")
    Fabricate(:post_localization, post:, locale: "fr", raw: "Un paragraphe.")
    Fabricate(
      :topic_localization,
      topic: post.topic,
      locale: "fr",
      title: "Un titre",
      excerpt: "Un paragraphe.",
    )
  end

  def export_cache
    described_class.new.export(@cache_path)
  end

  def clear_translations
    post.localizations.destroy_all
    post.topic.localizations.destroy_all
  end

  def snapshot_previous_site
    DB.exec("CREATE SCHEMA backup")
    %w[
      posts
      topics
      post_localizations
      topic_localizations
      post_custom_fields
      topic_custom_fields
      user_custom_fields
    ].each do |table|
      DB.exec("CREATE TABLE backup.#{table} AS TABLE public.#{table}")
      DB.exec("ALTER TABLE backup.#{table} ADD PRIMARY KEY (id)")
    end
  end

  describe "#restore_from_backup" do
    it "previews and restores onto different IDs without overwriting existing translations" do
      original = Fabricate(:user)
      mapping = UserCustomField.create!(user: original, name: "import_id", value: "translator")
      post.localizations.first.update!(localizer_user_id: original.id, cooked: "Old rendering")
      Fabricate(:post_localization, post:, locale: "es", post_version: post.version - 1)
      post.topic.update_column(:locale, "en")
      snapshot_previous_site
      destination = Fabricate(:post, raw: post.raw)
      destination.update_columns(locale: nil, cooked: "Existing HTML", version: 5)
      destination.topic.update_columns(
        title: post.topic.title,
        excerpt: post.topic.excerpt,
        locale: nil,
      )
      PostCustomField.find_by!(post:, name: "import_id").update!(post: destination)
      TopicCustomField.find_by!(topic: post.topic, name: "import_id").update!(
        topic: destination.topic,
      )
      translator = Fabricate(:user)
      mapping.update!(user: translator)
      Fabricate(:post_localization, post: destination, locale: "de")
      path = DB.query_single("SHOW search_path")
      cache = described_class.new

      expect(cache.restore_from_backup(dry_run: true)).to include(
        exported_post_translations: 1,
        exported_topic_translations: 1,
        stale_translations: 1,
        would_restore_locales: 2,
        would_restore_post_translations: 1,
        would_restore_topic_translations: 1,
        unmatched_post_translations: 0,
        unmatched_topic_translations: 0,
      )
      expect(DB.query_single("SHOW search_path")).to eq(path)
      expect(destination.reload.locale).to be_nil
      expect(destination.localizations.pluck(:locale)).to eq(["de"])
      expect(destination.topic.localizations).to be_empty

      expect(cache.restore_from_backup).to include(
        restored_post_translations: 1,
        restored_topic_translations: 1,
        restored_locales: 2,
      )
      expect(destination.reload.locale).to eq("en")
      expect(destination.cooked).to eq("Existing HTML")
      expect(destination.localizations.pluck(:locale)).to contain_exactly("fr", "de")
      expect(destination.localizations.find_by!(locale: "fr")).to have_attributes(
        cooked: "<p>Un paragraphe.</p>",
        post_version: 5,
        localizer_user_id: translator.id,
      )
      expect(destination.topic.localizations.pluck(:title)).to eq(["Un titre"])
      expect(
        DB.query_single("SELECT cooked FROM backup.post_localizations WHERE locale = 'fr'"),
      ).to eq(["Old rendering"])
      expect(DB.query_single("SHOW search_path")).to eq(path)
      expect(cache.restore_from_backup(dry_run: true)).to include(
        existing_translations: 2,
        would_restore_locales: 0,
        would_restore_post_translations: 0,
        would_restore_topic_translations: 0,
      )
      expect(cache.restore_from_backup[:existing_translations]).to eq(2)
    end

    it "counts unmatched translations for changed posts and ambiguous destination mappings" do
      snapshot_previous_site
      clear_translations
      post.update_column(:raw, "Edited since the last import")
      TopicCustomField.create!(topic: Fabricate(:topic), name: "import_id", value: "topic-1")
      expect(described_class.new.restore_from_backup(dry_run: true)).to include(
        ambiguous_topic_mappings: 2,
        unmatched_post_translations: 1,
        unmatched_topic_translations: 1,
        would_restore_post_translations: 0,
        would_restore_topic_translations: 0,
      )
      described_class.new.restore_from_backup
      expect(post.localizations.reload).to be_empty
      expect(post.topic.localizations.reload).to be_empty
    end

    it "skips locale-only records for both preview and direct recovery" do
      clear_translations
      snapshot_previous_site
      post.update_column(:locale, nil)
      cache = described_class.new

      expect(cache.restore_from_backup(dry_run: true)).to include(
        would_restore_locales: 0,
        would_restore_post_translations: 0,
        would_restore_topic_translations: 0,
      )
      expect(post.reload.locale).to be_nil

      expect(cache.restore_from_backup[:restored_locales]).to eq(0)
      expect(post.reload.locale).to be_nil
    end

    it "checks all required tables before applying anything" do
      snapshot_previous_site
      clear_translations
      DB.exec("DROP TABLE backup.topic_localizations")

      expect { described_class.new.restore_from_backup }.to raise_error(
        ArgumentError,
        /topic_localizations/,
      )
      expect(post.localizations.reload).to be_empty
    end

    it "pauses automatic translation only during the real restore and restores it on failure" do
      unless SiteSetting.respond_to?(:ai_translation_enabled)
        skip "Requires automatic translation settings"
      end
      SiteSetting.provider.save(:ai_translation_enabled, "t", SiteSetting.types[:bool])
      SiteSetting.refresh!
      snapshot_previous_site
      clear_translations
      listener =
        proc do
          expect(SiteSetting.ai_translation_enabled).to be(false)
          raise "processing failed"
        end
      DiscourseEvent.on(:post_process_localized_cooked, &listener)

      described_class.new.restore_from_backup(dry_run: true)
      expect(SiteSetting.ai_translation_enabled).to be(true)
      expect { described_class.new.restore_from_backup }.to raise_error("processing failed")
      expect(SiteSetting.ai_translation_enabled).to be(true)
      expect(post.localizations.reload).to be_empty
    ensure
      DiscourseEvent.off(:post_process_localized_cooked, &listener) if listener
    end
  end

  if sqlite_available
    describe "previewing translations" do
      it "counts each locale in the file and reports only changes a real import would make" do
        Fabricate(:post_localization, post:, locale: "es")
        Fabricate(:post_localization, post:, locale: "de")
        Fabricate(:post_localization, post:, locale: "it", post_version: post.version + 1)
        export_cache
        post.localizations.find_by!(locale: "de").destroy!
        post.localizations.find_by!(locale: "es").update!(post_version: post.version - 1)
        post.topic.localizations.destroy_all
        post.update_columns(locale: nil, cooked: "Placeholder", baked_version: nil)
        post.topic.update_column(:excerpt, nil)
        file_digest = Digest::SHA256.file(@cache_path).hexdigest
        cache = described_class.new

        expect(cache.stats(@cache_path)).to eq(
          exported_post_translations: 3,
          exported_topic_translations: 1,
        )
        preview = cache.import(@cache_path, dry_run: true)

        expect(preview).to include(
          exported_post_translations: 3,
          exported_topic_translations: 1,
          would_restore_post_translations: 2,
          would_restore_topic_translations: 1,
          existing_translations: 1,
          unmatched_topic_translations: 0,
          unmatched_post_translations: 0,
        )
        expect(post.reload.locale).to be_nil
        expect(post.cooked).to eq("Placeholder")
        expect(post.topic.excerpt).to be_nil
        expect(post.baked_version).to be_nil
        expect(post.localizations.pluck(:locale)).to contain_exactly("fr", "es", "it")
        expect(post.topic.localizations.reload).to be_empty
        expect(Digest::SHA256.file(@cache_path).hexdigest).to eq(file_digest)

        applied = cache.import(@cache_path)
        expect(applied[:restored_post_translations]).to eq(
          preview[:would_restore_post_translations],
        )
        expect(applied[:restored_topic_translations]).to eq(
          preview[:would_restore_topic_translations],
        )
        expect(cache.import(@cache_path, dry_run: true)).to include(
          would_restore_post_translations: 0,
          would_restore_topic_translations: 0,
          existing_translations: 4,
        )
      end

      it "ignores entries without translations in older files, including their locales and cooked HTML" do
        export_cache
        SQLite3::Database.open(@cache_path) do |db|
          db.execute(
            "UPDATE entries SET payload = json_set(payload, '$.translations', json_array()) WHERE kind = 'post'",
          )
        end
        clear_translations
        post.update_columns(locale: nil, cooked: "Existing post", baked_version: nil)
        cache = described_class.new

        expect(cache.import(@cache_path, dry_run: true)).to include(
          would_restore_locales: 0,
          would_restore_post_translations: 0,
          would_restore_topic_translations: 1,
        )
        expect(cache.import(@cache_path)[:restored_topic_translations]).to eq(1)
        expect(post.reload.locale).to be_nil
        expect(post.cooked).to eq("Existing post")
      end

      it "checks the reverse mapping against import IDs outside the file" do
        export_cache
        clear_translations
        PostCustomField.create!(post:, name: "import_id", value: "not-in-the-cache")
        cache = described_class.new

        expect(cache.import(@cache_path, dry_run: true)).to include(
          ambiguous_post_mappings: 1,
          unmatched_post_translations: 1,
          would_restore_post_translations: 0,
        )
        cache.import(@cache_path)
        expect(post.localizations.reload).to be_empty
      end

      it "previews and imports only IDs in the file, skipping unrelated destination mappings" do
        export_cache
        clear_translations
        other = Fabricate(:post)
        PostCustomField.create!(post: other, name: "import_id", value: "unrelated")
        TopicCustomField.create!(topic: other.topic, name: "import_id", value: "unrelated")
        output = StringIO.new
        cache = described_class.new(progress: output)

        expect(cache.import(@cache_path, dry_run: true)).to include(
          would_restore_post_translations: 1,
          would_restore_topic_translations: 1,
        )
        expect(output.string).to include(
          "Previewing posts 100% (1/1)",
          "Previewing topics 100% (1/1)",
        )
        expect(cache.import(@cache_path)[:post_misses]).to eq(0)
        expect(output.string).to include(
          "Importing posts 100% (1/1)",
          "Importing topics 100% (1/1)",
        )
      end

      it "counts unmatched translations even if the destination mapping is missing" do
        Fabricate(:post_localization, post:, locale: "es")
        export_cache
        post.update_column(:raw, "Edited on the destination")
        TopicCustomField.where(topic_id: post.topic_id, name: "import_id").delete_all

        expect(described_class.new.import(@cache_path, dry_run: true)).to include(
          unmatched_post_translations: 2,
          unmatched_topic_translations: 1,
          would_restore_post_translations: 0,
          would_restore_topic_translations: 0,
        )
      end

      it "checks human attribution and missing uploads while automatic translation is enabled" do
        user = Fabricate(:user)
        mapping = UserCustomField.create!(user:, name: "import_id", value: "localizer")
        post.topic.localizations.first.update!(localizer_user_id: user.id)
        post.localizations.first.update!(raw: "[file](upload://abc123.txt)")
        export_cache
        clear_translations
        mapping.destroy!
        SiteSetting.stubs(:ai_translation_enabled).returns(true)

        expect(described_class.new.import(@cache_path, dry_run: true)).to include(
          unmapped_localizers: 1,
          missing_uploads: 1,
          would_restore_post_translations: 0,
          would_restore_topic_translations: 0,
        )
      end

      it "shows zeros for a file with no translations" do
        clear_translations
        export_cache
        expect(described_class.new.stats(@cache_path)).to eq(
          exported_post_translations: 0,
          exported_topic_translations: 0,
        )
      end
    end

    describe "exporting translations after a restore" do
      it "streams translated records once and rejects duplicates across batches" do
        snapshot_previous_site
        DB.exec(<<~SQL)
          INSERT INTO backup.posts (id, raw, locale, version)
          SELECT 1000000 + i, 'Post ' || i, 'en', 1 FROM generate_series(1, 1004) i
        SQL
        DB.exec(<<~SQL)
          INSERT INTO backup.post_custom_fields (id, post_id, name, value)
          SELECT 1000000 + i, 1000000 + i, 'import_id',
                 CASE WHEN i = 1003 THEN 'post-1' ELSE 'extra-' || i END
            FROM generate_series(1, 1004) i
        SQL
        # One post has two languages and the last post has only a locale.
        DB.exec(<<~SQL)
          INSERT INTO backup.post_localizations
            (id, post_id, post_version, locale, raw, localizer_user_id, created_at, updated_at)
          SELECT 1000000 + i, 1000000 + i, 1, 'fr', 'Bonjour', -1, NOW(), NOW()
          FROM generate_series(1, 1003) i
          UNION ALL SELECT 1001004, 1000999, 1, 'de', 'Hallo', -1, NOW(), NOW()
        SQL
        output = StringIO.new
        cache = described_class.new(progress: output)

        expect(cache.export(@cache_path, from_backup: true)).to include(
          ambiguous_post_mappings: 2,
          exported_posts: 1002,
          exported_post_translations: 1003,
          exported_topic_translations: 1,
        )
        expect(output.string).to include(
          "Exporting posts",
          "Checking import IDs for 1004 posts",
          "Exporting topics",
          "100%",
          "Indexing export",
        )
        expect(output.string).not_to include("\e[")
        SQLite3::Database.open(@cache_path, readonly: true) do |db|
          expect(db.get_first_value("SELECT COUNT(*) FROM entries WHERE kind = 'post'")).to eq(1002)
          expect(
            db.get_first_value("SELECT payload FROM entries WHERE original_id = 'extra-1004'"),
          ).to be_nil
          multilingual =
            db.get_first_value("SELECT payload FROM entries WHERE original_id = 'extra-999'")
          expect(JSON.parse(multilingual).fetch("translations").pluck("locale")).to contain_exactly(
            "fr",
            "de",
          )
        end
        expect(cache.stats(@cache_path)).to include(exported_topic_translations: 1)
      end

      it "checks only candidates but rejects an import ID shared with an untranslated post" do
        snapshot_previous_site
        DB.exec(<<~SQL)
          INSERT INTO backup.posts (id, raw, version)
          SELECT 1000000 + i, 'Post ' || i, 1 FROM generate_series(1, 2000) i
        SQL
        DB.exec(<<~SQL)
          INSERT INTO backup.post_custom_fields (id, post_id, name, value)
          SELECT 1000000 + i, 1000000 + i, 'import_id',
                 CASE WHEN i = 2000 THEN 'post-1' ELSE 'extra-' || i END
            FROM generate_series(1, 2000) i
        SQL
        output = StringIO.new
        cache = described_class.new(progress: output)

        expect(cache.export(@cache_path, from_backup: true)).to include(
          ambiguous_post_mappings: 1,
          exported_post_translations: 0,
          exported_topic_translations: 1,
        )
        expect(output.string).to include("Checking import IDs for 1 post with translations")
      end

      it "compares complete IDs even beyond the custom field index limits" do
        prefix = "a" * 200
        PostCustomField.find_by!(post:, name: "import_id").update!(value: "#{prefix}1")
        PostCustomField.create!(post: Fabricate(:post), name: "import_id", value: "#{prefix}2")
        TopicCustomField.find_by!(topic: post.topic, name: "import_id").update!(value: prefix * 2)
        snapshot_previous_site

        expect(described_class.new.export(@cache_path, from_backup: true)).to include(
          exported_post_translations: 1,
          exported_topic_translations: 1,
        )
      end

      it "excludes locale-only and cooked-only records from regular and backup exports" do
        clear_translations
        post.topic.update_column(:locale, "en")
        snapshot_previous_site
        cache = described_class.new(progress: StringIO.new)

        [false, true].each do |from_backup|
          expect(cache.export(@cache_path, from_backup:)).to include(
            exported_post_translations: 0,
            exported_topic_translations: 0,
          )
          SQLite3::Database.open(@cache_path, readonly: true) do |db|
            expect(db.get_first_value("SELECT COUNT(*) FROM entries")).to eq(0)
          end
        end
      end

      it "exports current translations and skips stale versions and untranslated records" do
        post.update_column(:locale, nil)
        Fabricate(:post_localization, post:, locale: "es")
        Fabricate(:post_localization, post:, locale: "de", post_version: post.version - 1)
        PostCustomField.create!(
          post: Fabricate(:post, locale: nil),
          name: "import_id",
          value: "empty",
        )
        snapshot_previous_site
        cache = described_class.new

        expect(cache.export(@cache_path, from_backup: true)).to include(
          exported_posts: 1,
          exported_post_translations: 2,
          stale_translations: 1,
        )
        clear_translations
        cache.import(@cache_path)
        expect(post.localizations.reload.pluck(:locale)).to contain_exactly("fr", "es")
      end

      it "excludes deleted sources and ambiguous mappings on the same record" do
        snapshot_previous_site
        DB.exec("UPDATE backup.posts SET deleted_at = NOW()")
        DB.exec(<<~SQL)
          INSERT INTO backup.topic_custom_fields (id, topic_id, name, value)
          VALUES (1000000, #{post.topic_id}, 'import_id', 'different')
        SQL
        expect(described_class.new.export(@cache_path, from_backup: true)).to include(
          ambiguous_topic_mappings: 2,
          exported_post_translations: 0,
          exported_topic_translations: 0,
        )
      end

      it "reads the previous site's translations and user mappings and imports only into the restored site" do
        source_user = Fabricate(:user)
        mapping = UserCustomField.create!(user: source_user, name: "import_id", value: "translator")
        post.localizations.first.update!(
          localizer_user_id: source_user.id,
          cooked: "<p>Old rendering</p>",
        )
        post.topic.update_column(:locale, "en")
        snapshot_previous_site

        destination_user = Fabricate(:user)
        mapping.update!(user: destination_user)
        clear_translations
        post.update_columns(locale: nil, cooked: "Existing post", baked_version: nil)
        post.topic.update_column(:locale, nil)
        Fabricate(:post_localization, post:, locale: "de")
        before_path = DB.query_single("SHOW search_path")

        counts = described_class.new.export(@cache_path, from_backup: true)

        expect(counts[:exported_post_translations]).to eq(1)
        expect(counts[:exported_topic_translations]).to eq(1)
        expect(DB.query_single("SHOW search_path")).to eq(before_path)
        expect(described_class.new.import(@cache_path, dry_run: true)).to include(
          exported_post_translations: 1,
          exported_topic_translations: 1,
          would_restore_post_translations: 1,
          would_restore_topic_translations: 1,
        )
        expect(post.localizations.reload.pluck(:locale)).to eq(["de"])
        expect(post.topic.localizations.reload).to be_empty

        described_class.new.import(@cache_path)

        expect(post.reload.locale).to eq("en")
        expect(post.cooked).to eq("Existing post")
        expect(post.baked_version).to be_nil
        expect(post.localizations.pluck(:locale)).to contain_exactly("fr", "de")
        french = post.localizations.find_by!(locale: "fr")
        expect(french.localizer_user_id).to eq(destination_user.id)
        expect(french.cooked).to eq("<p>Un paragraphe.</p>")
        expect(post.topic.locale).to eq("en")
        expect(post.topic.localizations.pluck(:title)).to eq(["Un titre"])
        expect(DB.query_single("SELECT cooked FROM backup.post_localizations")).to eq(
          ["<p>Old rendering</p>"],
        )
      end

      it "uses the old post's raw and the old topic's first post when checking source content" do
        snapshot_previous_site
        clear_translations
        post.update_column(:raw, "New content in the restored site")

        described_class.new.export(@cache_path, from_backup: true)
        described_class.new.import(@cache_path)

        expect(post.localizations.reload).to be_empty
        expect(post.topic.localizations.reload).to be_empty
      end

      it "rejects a missing or incomplete backup without falling back to public or replacing a previous export" do
        export_cache
        before_path = DB.query_single("SHOW search_path")
        expect { described_class.new.export(@cache_path, from_backup: true) }.to raise_error(
          ArgumentError,
          /backup schema/,
        )

        snapshot_previous_site
        DB.exec("DROP TABLE backup.topic_localizations")
        expect { described_class.new.export(@cache_path, from_backup: true) }.to raise_error(
          ArgumentError,
          /topic_localizations/,
        )
        expect(DB.query_single("SHOW search_path")).to eq(before_path)

        clear_translations
        described_class.new.import(@cache_path)
        expect(post.topic.localizations.reload.pluck(:title)).to eq(["Un titre"])
      end
    end

    it "restores onto different IDs and versions and rebuilds first-post excerpts" do
      export_cache
      destination = Fabricate(:post, raw: post.raw, version: 4)
      destination.topic.update_column(:title, post.topic.title)
      destination.update_columns(baked_version: nil, cooked: "temporary")
      PostCustomField.where(post_id: post.id, name: "import_id").update_all(post_id: destination.id)
      TopicCustomField.where(topic_id: post.topic_id, name: "import_id").update_all(
        topic_id: destination.topic_id,
      )

      counts = described_class.new.import(@cache_path)

      expect(destination.reload.cooked).to eq(post.cooked)
      expect(destination.baked_version).to eq(Post::BAKED_VERSION)
      expect(destination.locale).to eq("en")
      localization = destination.localizations.find_by!(locale: "fr")
      expect(localization.post_version).to eq(4)
      expect(localization.raw).to eq("Un paragraphe.")
      translated_topic = destination.topic.localizations.find_by!(locale: "fr")
      expect(translated_topic.title).to eq("Un titre")
      expect(translated_topic.excerpt).to eq("Un paragraphe.")
      expect(counts[:cooked_hits]).to eq(1)
    end

    it "misses changed raw and changed identity without restoring translations" do
      export_cache
      clear_translations
      post.update_columns(raw: "Changed raw", cooked: "changed", baked_version: nil)
      counts = described_class.new.import(@cache_path)
      expect(post.reload.cooked).to eq("changed")
      expect(post.localizations).to be_empty
      expect(counts[:post_misses]).to eq(1)

      post.update_column(:raw, "A paragraph with **bold** text.")
      PostCustomField.where(post_id: post.id, name: "import_id").update_all(value: "other-post")
      described_class.new.import(@cache_path)
      expect(post.localizations).to be_empty
    end

    it "preserves destination translations when restoration is repeated" do
      export_cache
      clear_translations
      post.update_column(:cooked, "<p>Existing content</p>")
      described_class.new.import(@cache_path)
      post
        .localizations
        .find_by!(locale: "fr")
        .update!(raw: "Manually edited", cooked: "<p>Manually edited</p>")
      described_class.new.import(@cache_path)
      expect(post.reload.cooked).to eq("<p>Existing content</p>")
      expect(post.localizations.count).to eq(1)
      expect(post.localizations.reload.first.raw).to eq("Manually edited")
      expect(post.topic.localizations.count).to eq(1)
    end

    it "excludes stale post translations and ambiguous original IDs" do
      post.localizations.update_all(post_version: post.version + 1)
      counts = export_cache
      clear_translations
      described_class.new.import(@cache_path)
      expect(post.localizations).to be_empty
      expect(counts[:stale_translations]).to eq(1)
      expect(counts[:exported_posts]).to eq(0)

      Fabricate(:post_localization, post:, locale: "fr")
      PostCustomField.create!(post: Fabricate(:post), name: "import_id", value: "post-1")
      counts = export_cache
      expect(counts[:exported_posts]).to eq(0)
    end

    it "rejects changed topic titles independently of post translations" do
      export_cache
      clear_translations
      post.topic.update!(title: "A different title")
      described_class.new.import(@cache_path)
      expect(post.localizations.count).to eq(1)
      expect(post.topic.localizations).to be_empty
    end

    it "refreshes an outdated destination translation for the current version" do
      export_cache
      post.update_column(:version, post.version + 1)
      post.localizations.first.update!(raw: "Older translation")

      described_class.new.import(@cache_path)

      expect(post.localizations.reload.pluck(:post_version, :raw)).to eq(
        [[post.version, "Un paragraphe."]],
      )
    end

    it "recooks translations when rendering settings change" do
      export_cache
      clear_translations
      post.update_column(:baked_version, nil)
      SiteSetting.enable_emoji = !SiteSetting.enable_emoji
      counts = described_class.new.import(@cache_path)
      expect(counts[:cooked_hits]).to eq(0)
      expect(post.localizations.reload.first.cooked).to include("Un paragraphe.")
    end

    it "reuses cooked content when only settings seeded per site differ" do
      export_cache
      post.update_columns(cooked: "temporary", baked_version: nil)
      SiteSetting.vapid_private_key = SecureRandom.hex
      SiteSetting.push_api_secret_key = SecureRandom.hex
      SiteSetting.notification_email = "noreply@destination.example"

      counts = described_class.new.import(@cache_path)

      expect(counts[:cooked_hits]).to eq(1)
      expect(post.reload.cooked).to eq("<p>A paragraph with <strong>bold</strong> text.</p>")
    end

    it "rewrites cached HTML and translated raw when the destination hostname changes" do
      source_url = Discourse.base_url
      raw = "[link](#{source_url}/t/123)"
      cooked = "<p><a href=\"#{source_url}/t/123\">link</a></p>"
      post.update_columns(raw:, cooked:)
      post.localizations.first.update!(raw:, cooked:)
      export_cache
      clear_translations
      post.update_columns(cooked: "temporary", baked_version: nil)
      Discourse.stubs(:base_url).returns("https://destination.example")

      counts = described_class.new.import(@cache_path)

      expect(post.reload.cooked).to include('href="https://destination.example/t/123"')
      translation = post.localizations.reload.first
      expect(translation.raw).to eq("[link](https://destination.example/t/123)")
      expect(translation.cooked).to include('href="https://destination.example/t/123"')
      expect(counts[:rewritten_fields]).to be >= 2
    end

    it "checks upload dependencies even for plain attachment links" do
      upload = Fabricate(:upload)
      post.update_columns(
        raw: "[attachment](#{upload.short_url})",
        cooked: "<p><a href=\"#{upload.url}\">attachment</a></p>",
      )
      post.link_post_uploads
      expect(post.uploads).to contain_exactly(upload)
      export_cache
      post.update_column(:baked_version, nil)
      upload.update_column(:url, "/uploads/changed/attachment.png")

      counts = described_class.new.import(@cache_path)

      expect(counts[:cooked_hits]).to eq(0)
      expect(counts[:cooked_misses]).to eq(1)
    end

    it "recooks dynamic markup without reusing source-specific mention IDs" do
      source_cooked = '<p><a class="mention" data-user-id="123456">@someone</a></p>'
      post.update_columns(cooked: source_cooked)
      post.localizations.first.update!(cooked: source_cooked)
      export_cache
      clear_translations
      post.update_columns(cooked: "temporary", baked_version: nil)

      counts = described_class.new.import(@cache_path)

      expect(counts[:cooked_hits]).to eq(0)
      expect(post.reload.cooked).not_to include("123456")
      expect(post.localizations.reload.first.cooked).to include("Un paragraphe.")
    end

    it "maps human localizers by original ID and preserves multiple locales" do
      source_user = Fabricate(:user)
      destination_user = Fabricate(:user)
      mapping = UserCustomField.create!(user: source_user, name: "import_id", value: "translator-1")
      post.localizations.first.update!(localizer_user_id: source_user.id)
      Fabricate(:post_localization, post:, locale: "de", raw: "Ein Absatz.")
      export_cache
      clear_translations
      mapping.update!(user: destination_user)

      described_class.new.import(@cache_path)

      expect(post.localizations.reload.pluck(:locale, :localizer_user_id)).to contain_exactly(
        ["fr", destination_user.id],
        ["de", Discourse::SYSTEM_USER_ID],
      )
    end

    it "preserves the previous export when a duplicate crosses SQLite insert batches" do
      export_cache
      original = Digest::SHA256.file(@cache_path).hexdigest
      expect do
        described_class::Store.write(@cache_path, {}) do |store|
          401.times { |i| store.put("post", (i % 400).to_s, "hash", { "translations" => [] }) }
        end
      end.to raise_error(SQLite3::ConstraintException)
      expect(Digest::SHA256.file(@cache_path).hexdigest).to eq(original)
    end

    it "preserves the previous file when a replacement export fails" do
      export_cache
      expect do
        described_class::Store.write(@cache_path, {}) { raise "interrupted" }
      end.to raise_error("interrupted")

      clear_translations
      FileUtils.mv(@cache_path, "#{@cache_path}.copy")
      described_class.new.import("#{@cache_path}.copy")
      expect(post.localizations.reload.pluck(:raw)).to eq(["Un paragraphe."])
    end

    it "rejects a missing or incompatible cache before writing" do
      expect { described_class.new.import(@cache_path) }.to raise_error(ArgumentError, /not found/)
      expect(File.exist?(@cache_path)).to be(false)
      export_cache
      SQLite3::Database.open(@cache_path) do |db|
        db.execute("UPDATE metadata SET value = '999' WHERE key = 'format_version'")
      end
      clear_translations

      expect { described_class.new.import(@cache_path) }.to raise_error(
        ArgumentError,
        /Unsupported/,
      )
      expect(post.localizations.reload).to be_empty
    end

    describe "temporarily disabling automatic translation" do
      before do
        unless SiteSetting.respond_to?(:ai_translation_enabled)
          skip "Requires automatic translation settings"
        end
        SiteSetting.provider.save(:ai_translation_enabled, "t", SiteSetting.types[:bool])
        SiteSetting.refresh!
        SiteSetting.ai_translation_backfill_start_date = ""
        export_cache
        clear_translations
      end

      it "pauses automatic translation while applying the cache and restores the original settings" do
        observed = []
        listener = proc { observed << SiteSetting.ai_translation_enabled }
        DiscourseEvent.on(:post_process_localized_cooked, &listener)

        described_class.new.import(@cache_path)

        expect(observed).to eq([false])
        expect(SiteSetting.ai_translation_enabled).to be(true)
        expect(SiteSetting.ai_translation_backfill_start_date).to be_blank
        expect(post.localizations.reload.pluck(:locale)).to eq(["fr"])
      ensure
        DiscourseEvent.off(:post_process_localized_cooked, &listener)
      end

      it "restores the original setting if applying a translation fails" do
        listener = proc { raise "processing failed" }
        DiscourseEvent.on(:post_process_localized_cooked, &listener)

        expect { described_class.new.import(@cache_path) }.to raise_error("processing failed")

        expect(SiteSetting.ai_translation_enabled).to be(true)
        expect(SiteSetting.ai_translation_backfill_start_date).to be_blank
      ensure
        DiscourseEvent.off(:post_process_localized_cooked, &listener)
      end

      it "keeps automatic translation disabled when it was already off" do
        SiteSetting.ai_translation_enabled = false

        described_class.new.import(@cache_path)

        expect(SiteSetting.ai_translation_enabled).to be(false)
        expect(post.localizations.reload.pluck(:locale)).to eq(["fr"])
      end

      it "leaves the setting enabled for a preview" do
        expect(described_class.new.import(@cache_path, dry_run: true)).to include(
          would_restore_post_translations: 1,
          would_restore_topic_translations: 1,
        )
        expect(SiteSetting.ai_translation_enabled).to be(true)
        expect(post.localizations.reload).to be_empty
      end
    end

    it "skips translations attributed to an ambiguous source user" do
      translator = Fabricate(:user)
      [translator, Fabricate(:user)].each do |user|
        UserCustomField.create!(user:, name: "import_id", value: "shared")
      end
      post.localizations.first.update!(localizer_user_id: translator.id)
      counts = export_cache
      clear_translations

      described_class.new.import(@cache_path)

      expect(counts[:unmapped_localizers]).to eq(1)
      expect(post.localizations.reload).to be_empty
    end

    it "skips posts with a conflicting source locale" do
      export_cache
      clear_translations
      post.update_column(:locale, "de")

      described_class.new.import(@cache_path)

      expect(post.reload.locale).to eq("de")
      expect(post.localizations).to be_empty
    end

    it "ignores duplicate destination mappings" do
      export_cache
      clear_translations
      duplicate = Fabricate(:post, raw: post.raw)
      PostCustomField.create!(post: duplicate, name: "import_id", value: "post-1")

      counts = described_class.new.import(@cache_path)

      expect(counts[:ambiguous_post_mappings]).to eq(2)
      expect(post.localizations.reload).to be_empty
      expect(duplicate.localizations).to be_empty
    end
  end
end
