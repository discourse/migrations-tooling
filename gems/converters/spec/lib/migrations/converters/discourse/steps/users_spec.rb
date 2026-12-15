# frozen_string_literal: true

RSpec.describe Migrations::Converters::Discourse::Users do
  include_context "with intermediate database"

  it "distinguishes custom, gravatar and absent avatars and preserves upload type strings" do
    processor = described_class.processor_class.new({})
    processor.setup
    [
      { avatar_custom_upload_id: 7 },
      { gravatar_upload_id: 7 },
      {},
    ].each_with_index do |avatar, index|
      processor.process(
        avatar.merge(
          id: index + 1,
          username: "user#{index}",
          created_at: Time.utc(2020),
          trust_level: 1,
          uploaded_avatar_id: avatar.values.first,
          avatar_url: avatar.empty? ? nil : "/avatar#{index}.png",
        ),
      )
    end
    expect(@db.query_array("SELECT avatar_type FROM users ORDER BY original_id")).to eq(
      [[1], [2], [nil]],
    )
    expect(rows("upload_sources").map { |row| row[:type] }).to eq(%w[avatar avatar])
  end
end
