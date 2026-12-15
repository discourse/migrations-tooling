# frozen_string_literal: true

RSpec.describe "imported group bios and addresses", :rails do
  include_context "with isolated COPY tables"

  it "cooks the bio and keeps only valid, unclaimed incoming addresses" do
    isolate_table("groups")
    Fabricate(:group, incoming_email: "taken@example.com")
    @source.execute(<<~SQL)
      INSERT INTO groups (original_id, name, bio_raw, incoming_email)
      VALUES (1, 'group_one', '**hello**', ' One@Example.com|two@example.com '),
             (2, 'group_two', '', 'two@example.com'), (3, 'group_three', NULL, 'invalid'),
             (4, 'group_four', NULL, 'taken@example.com')
    SQL

    run_step(Migrations::Importer::Steps::Groups)

    expect(
      destination.query_array("SELECT name, incoming_email FROM groups ORDER BY id").to_h,
    ).to eq(
      "group_one" => "one@example.com|two@example.com",
      "group_two" => nil,
      "group_three" => nil,
      "group_four" => nil,
    )
    expect(
      destination.query_array("SELECT bio_cooked FROM groups WHERE name = 'group_one'").to_a,
    ).to eq([PrettyText.cook("**hello**")])
    expect(
      destination.query_array("SELECT bio_cooked FROM groups WHERE name = 'group_two'").to_a,
    ).to eq([nil])
    expect(reporter).to have_received(:notice).at_least(3).times
  end
end
