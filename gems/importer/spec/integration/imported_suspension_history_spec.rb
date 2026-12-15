# frozen_string_literal: true

RSpec.describe "imported suspension history", :rails do
  include_context "with isolated COPY tables"

  it "records mapped users and reasons once per period across reruns" do
    isolate_table("user_histories")
    users = Migrations::Importer::MappingType::USERS
    @source.execute("INSERT INTO mapped.ids VALUES (1, ?, 101), (2, ?, 102)", users, users)
    @source.execute(<<~SQL)
      INSERT INTO user_suspensions (user_id, suspended_at, suspended_by_id, reason, suspended_till)
      VALUES (1, '2020-01-01T00:00:00Z', 2, 'first', NULL), (1, '2020-02-01 02:00:00+02:00', 3, 'second', '2020-02-05 03:00:00+02:00'),
             (99, '2020-03-01T00:00:00Z', 3, 'unknown user', NULL), (1, 'not a timestamp', NULL, 'invalid', NULL)
    SQL

    2.times { run_step(Migrations::Importer::Steps::SuspensionHistories) }

    expect(
      destination.query_array(
        "SELECT expires_at::text FROM user_histories WHERE details = 'second'",
      ).to_a,
    ).to eq(["2020-02-05 01:00:00"])
    expect(reporter).to have_received(:notice).with(/invalid timestamp/).twice

    expect(
      destination.query_array(
        "SELECT target_user_id, acting_user_id, action, details FROM user_histories ORDER BY created_at",
      ).to_a,
    ).to eq(
      [
        [101, 102, UserHistory.actions[:suspend_user], "first"],
        [101, Discourse::SYSTEM_USER_ID, UserHistory.actions[:suspend_user], "second"],
      ],
    )
  end
end
