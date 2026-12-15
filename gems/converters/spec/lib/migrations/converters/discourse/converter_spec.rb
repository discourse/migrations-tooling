# frozen_string_literal: true

RSpec.describe Migrations::Converters::Discourse::Converter do
  describe "step args" do
    it "builds a fresh source adapter per step so concurrent steps don't share a connection" do
      adapters = [
        instance_double(Migrations::Converters::Adapter::Postgres),
        instance_double(Migrations::Converters::Adapter::Postgres),
      ]
      allow(Migrations::Converters::Adapter::Postgres).to receive(:new).and_return(*adapters)

      converter = described_class.new(source_db: { host: "localhost" })

      first = converter.step_args(:first_step)[:source_db]
      second = converter.step_args(:second_step)[:source_db]

      expect(first).to be(adapters[0])
      expect(second).to be(adapters[1])
      expect(Migrations::Converters::Adapter::Postgres).to have_received(:new).with(
        { host: "localhost" },
      ).twice
    end

    context "with the Posts step", :discourse do
      let(:source_db) { instance_double(Migrations::Converters::Adapter::Postgres) }

      before do
        allow(Migrations::Converters::Adapter::Postgres).to receive(:new).and_return(source_db)
        allow(source_db).to receive(:close)
        allow(source_db).to receive(:query).with("SELECT username FROM users").and_return([])
        allow(source_db).to receive(:query).with("SELECT name FROM groups").and_return([])
        allow(source_db).to receive(:query).with("SELECT name FROM custom_emojis").and_return([])
        allow(source_db).to receive(:query).with("SELECT name FROM tags").and_return([])
        allow(source_db).to receive(:query).with(
          "SELECT name, value FROM site_settings",
        ).and_return([])
        allow(source_db).to receive(:query).with(a_string_including("FROM categories")).and_return(
          [],
        )

        # The bundle is a build artifact, not something this spec is about, and
        # the suite already keeps one warm.
        allow(Migrations::Converters::MarkdownEngine::Bundle).to receive(:load_or_build).and_return(
          MarkdownEngineHelper.bundle,
        )
      end

      def posts_args(settings = {})
        described_class.new(settings).shared_step_args(Migrations::Converters::Discourse::Posts)
      end

      it "loads the source group names and here_mention setting for mention classification" do
        allow(source_db).to receive(:query).with("SELECT name FROM groups").and_return(
          [{ name: "staff" }, { name: "moderators" }],
        )
        allow(source_db).to receive(:query).with(
          "SELECT name, value FROM site_settings",
        ).and_return([{ name: "here_mention", value: "everyone" }])

        args = posts_args

        expect(args[:group_names]).to eq(%w[staff moderators])
        expect(args[:here_mention]).to eq("everyone")
      end

      it "falls back to the default here_mention when the source has no such setting" do
        args = posts_args

        expect(args[:group_names]).to eq([])
        expect(args[:here_mention]).to eq("here")
      end

      it "builds the mention gate from usernames, group names, here_mention and all" do
        allow(source_db).to receive(:query).with("SELECT username FROM users").and_return(
          [{ username: "alice" }, { username: "Bob" }],
        )
        allow(source_db).to receive(:query).with("SELECT name FROM groups").and_return(
          [{ name: "Staff" }],
        )
        allow(source_db).to receive(:query).with(
          "SELECT name, value FROM site_settings",
        ).and_return([{ name: "here_mention", value: "everyone" }])

        gate = posts_args[:mention_names]

        expect(gate).to be_a(Migrations::CompactStringSet)
        expect(gate.include?("alice")).to be true
        expect(gate.include?("bob")).to be true
        expect(gate.include?("staff")).to be true
        expect(gate.include?("everyone")).to be true
        expect(gate.include?("all")).to be true
        expect(gate.include?("nobody")).to be false
      end

      it "gives the hashtag gate and the engine the same category slugs and tag names" do
        allow(source_db).to receive(:query).with(a_string_including("FROM categories")).and_return(
          [{ slug: "Support", parent_slug: nil }, { slug: "Billing", parent_slug: "Support" }],
        )
        allow(source_db).to receive(:query).with("SELECT name FROM tags").and_return(
          [{ name: "Release" }],
        )

        args = posts_args
        gate = args[:hashtag_names]

        expect(gate).to be_a(Migrations::CompactStringSet)
        expect(gate.size).to eq(4)
        expect(gate.include?("support")).to be true
        expect(gate.include?("billing")).to be true
        expect(gate.include?("support:billing")).to be true
        expect(gate.include?("release")).to be true

        expect(args[:markdown_config].category_lookup_slugs).to contain_exactly(
          "support",
          "billing",
        )
        expect(args[:markdown_config].tag_names).to eq(%w[release])
      end

      it "gives the engine YAML defaults with the source's persisted overrides" do
        allow(source_db).to receive(:query).with(
          "SELECT name, value FROM site_settings",
        ).and_return(
          [
            { name: "enable_markdown_typographer", value: "f" },
            { name: "title", value: "not a markdown setting" },
          ],
        )

        settings = posts_args[:markdown_config].settings

        expect(settings["enable_mentions"]).to be true
        expect(settings["enable_markdown_typographer"]).to be false
        expect(settings).not_to have_key("title")
      end

      it "loads the source custom emoji names for emoji extraction" do
        allow(source_db).to receive(:query).with("SELECT name FROM custom_emojis").and_return(
          [{ name: "parrot" }, { name: "+1" }],
        )

        expect(posts_args[:custom_emoji_names]).to eq(%w[parrot +1])
      end

      it "keeps the shared data out of every worker's own args" do
        converter = described_class.new({})

        expect(converter.step_args(Migrations::Converters::Discourse::Posts).keys).to eq(
          [:source_db],
        )
        expect(converter.shared_step_args(Migrations::Converters::Discourse::Users)).to eq({})
      end

      it "closes the connection it opened for the shared data" do
        args = posts_args

        expect(args).not_to have_key(:source_db)
        expect(source_db).to have_received(:close)
      end

      it "maps each source host to its path prefix (base URL and former domains)" do
        args =
          posts_args(
            source_site: {
              base_url: "https://forum.example.com/forum",
              former_domains: %w[http://old.example.com older.example.com],
            },
          )

        expect(args[:internal_link_hosts]).to eq(
          "forum.example.com" => "/forum",
          "old.example.com" => nil,
          "older.example.com" => nil,
        )
        expect(args[:internal_link_base_prefix]).to eq("/forum")
      end

      it "keeps a distinct prefix per entry (root former domain, subfolder base)" do
        args =
          posts_args(
            source_site: {
              base_url: "https://www.example.com/community",
              former_domains: %w[https://old.example.com https://legacy.example.com/board],
            },
          )

        expect(args[:internal_link_hosts]).to eq(
          "www.example.com" => "/community",
          "old.example.com" => nil,
          "legacy.example.com" => "/board",
        )
        expect(args[:internal_link_base_prefix]).to eq("/community")
      end

      it "prefers the base URL prefix when a former URL has the same host" do
        args =
          posts_args(
            source_site: {
              base_url: "https://www.example.com/community",
              former_domains: %w[https://www.example.com],
            },
          )

        expect(args[:internal_link_hosts]).to eq("www.example.com" => "/community")
        expect(args[:internal_link_base_prefix]).to eq("/community")
      end

      it "leaves the base prefix nil when the base URL sits at the root" do
        args =
          posts_args(
            source_site: {
              base_url: "https://forum.example.com",
              former_domains: %w[https://old.example.com/forum],
            },
          )

        expect(args[:internal_link_hosts]).to eq(
          "forum.example.com" => nil,
          "old.example.com" => "/forum",
        )
        expect(args[:internal_link_base_prefix]).to be_nil
      end

      it "drops the port and normalizes a trailing slash in the prefix" do
        args =
          posts_args(
            source_site: {
              base_url: "https://forum.example.com:8080/forum/",
              former_domains: %w[old.example.com],
            },
          )

        expect(args[:internal_link_hosts]).to eq(
          "forum.example.com" => "/forum",
          "old.example.com" => nil,
        )
        expect(args[:internal_link_base_prefix]).to eq("/forum")
      end

      it "leaves the host map empty and the base prefix nil with no source site" do
        args = posts_args

        expect(args[:internal_link_hosts]).to be_empty
        expect(args[:internal_link_base_prefix]).to be_nil
      end

      it "raises a clear error for a malformed source_site URL" do
        expect { posts_args(source_site: { base_url: "https://exa mple.com" }) }.to raise_error(
          /Invalid source_site URL/,
        )
      end
    end
  end
end
