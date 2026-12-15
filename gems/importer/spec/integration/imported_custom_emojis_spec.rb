# frozen_string_literal: true

RSpec.describe "imported custom emojis", :rails do
  include_context "with isolated COPY tables"

  it "retains mapped images, skips unusable shortcodes and protects referenced uploads" do
    isolate_table("custom_emojis")
    isolate_table("upload_references")
    @source.execute(
      "INSERT INTO mapped.ids VALUES ('image', ?, 48), (22, ?, 32)",
      Migrations::Importer::MappingType::UPLOADS,
      Migrations::Importer::MappingType::USERS,
    )
    @source.execute(<<~SQL)
      INSERT INTO custom_emojis (original_id, name, upload_id, user_id)
      VALUES (1, 'migration_parrot', 'image', 22), (2, 'migration_party', 'image', NULL),
             (3, 'No Spaces', 'image', 22), (4, 'migration_lost', 'missing', 22),
             (5, 'migration_parrot', 'image', NULL)
    SQL
    run_step(Migrations::Importer::Steps::CustomEmojis)
    destination.query_array("DELETE FROM upload_references").to_a
    run_step(Migrations::Importer::Steps::CustomEmojis)

    expect(
      destination.query_array(
        "SELECT name, upload_id, user_id FROM custom_emojis ORDER BY id",
      ).to_a,
    ).to eq([["migration_parrot", 48, 32], ["migration_party", 48, Discourse::SYSTEM_USER_ID]])
    expect(
      destination.query_array(
        "SELECT e.name FROM custom_emojis e JOIN upload_references r ON r.target_id = e.id AND r.upload_id = e.upload_id WHERE r.target_type = 'CustomEmoji'",
      ).to_a,
    ).to contain_exactly("migration_parrot", "migration_party")
    expect(reporter).to have_received(:notice).with(/migration_lost.*upload/).at_least(:once)
  end
end
