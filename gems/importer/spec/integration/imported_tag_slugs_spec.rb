# frozen_string_literal: true

RSpec.describe "imported tag slugs", :rails do
  include_context "with isolated COPY tables"

  it "uses the core slug and leaves collisions blank, including within a COPY batch" do
    isolate_table("tags")
    destination.query_array(<<~SQL).to_a
      INSERT INTO tags (name, slug, created_at, updated_at) VALUES ('older', 'already-used', now(), now())
    SQL
    names = ["café", "cafe", "already_used", "123", "new tag", "new-tag"]
    names.each_with_index do |name, index|
      @source.execute(
        "INSERT INTO tags (original_id, name, slug) VALUES (?, ?, ?)",
        index + 1,
        name,
        "source-slug",
      )
    end

    core_tag = Tag.new(name: "café")
    core_tag.valid?
    run_step(Migrations::Importer::Steps::Tags)

    expect(destination.query_array("SELECT name, slug FROM tags ORDER BY id").to_h).to eq(
      "older" => "already-used",
      "café" => core_tag.slug,
      "cafe" => "",
      "already_used" => "",
      "123" => "",
      "new-tag" => "new-tag",
    )
    core_id = destination.query_array("SELECT id FROM tags WHERE name = 'new-tag'").to_a.first
    expect(
      @source.query_array(
        "SELECT discourse_id FROM mapped.ids WHERE original_id IN (5, 6) ORDER BY original_id",
      ),
    ).to eq([[core_id], [core_id]])
  end
end
