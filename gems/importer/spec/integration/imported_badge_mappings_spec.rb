# frozen_string_literal: true

RSpec.describe "imported badge mappings", :rails do
  include_context "with isolated COPY tables"

  it "resolves source grouping IDs and recognizes a numeric existing badge" do
    isolate_table("badges")
    @source.execute(<<~SQL)
      INSERT INTO badges (original_id, name, badge_type_id, badge_grouping_id, existing_id)
      VALUES (1, 'Grouped', 2, 1, NULL), (2, 'Fallback', 2, 999, NULL), (3, 'Existing', 2, NULL, 42)
    SQL
    @source.execute(
      "INSERT INTO mapped.ids VALUES (1, ?, 19)",
      Migrations::Importer::MappingType::BADGE_GROUPINGS,
    )
    destination.query_array(<<~SQL).to_a
      INSERT INTO badges SELECT * FROM public.badges LIMIT 1
    SQL
    destination.query_array("UPDATE badges SET id = 42").to_a

    run_step(Migrations::Importer::Steps::Badges)

    expect(
      destination.query_array("SELECT name, badge_grouping_id FROM badges WHERE id <> 42").to_h,
    ).to eq("Grouped" => 19, "Fallback" => BadgeGrouping::Other)
    expect(
      @source.query_value(
        "SELECT discourse_id FROM mapped.ids WHERE original_id = 3 AND type = ?",
        Migrations::Importer::MappingType::BADGES,
      ),
    ).to eq(42)
  end
end
