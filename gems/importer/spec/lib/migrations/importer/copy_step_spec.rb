# frozen_string_literal: true

RSpec.describe "Migrations::Importer::CopyStep" do
  before do
    unless defined?(Discourse::SYSTEM_USER_ID)
      stub_const("Discourse", Module.new)
      stub_const("Discourse::SYSTEM_USER_ID", -1)
    end
  end

  around do |example|
    Dir.mktmpdir do |directory|
      @database = Migrations::Database::Connection.new(path: File.join(directory, "records.db"))
      @database.execute("CREATE TABLE records (id INTEGER)")
      @database.execute("INSERT INTO records VALUES (1), (2), (3), (4)")
      example.run
    ensure
      @database&.close
    end
  end

  let(:step_class) do
    Class.new(Migrations::Importer::CopyStep) do
      rows_query "SELECT id FROM records WHERE id >= ? ORDER BY id", 2

      attr_reader :events
      public :fetch_rows, :total_count, :after_commit_of_skipped_rows

      private

      def setup
        @events = []
      end

      def transform_row(row)
        @events << [:transform, row[:id]]
        { id: row[:id] * 10 } if row[:id].odd?
      end

      def update_progressbar
        @events << [:progress, @stats.skip_count]
      end
    end
  end
  let(:step) { step_class.new(@database, nil, nil, nil) }

  describe "#total_count" do
    it "counts rows without query parameters" do
      step_class.total_rows_query "SELECT COUNT(*) FROM records"

      expect(step.total_count).to eq(4)
    end

    it "forwards a query parameter to the database" do
      step_class.total_rows_query "SELECT COUNT(*) FROM records WHERE id >= ?", 2

      expect(step.total_count).to eq(3)
    end

    it "forwards multiple query parameters in order" do
      step_class.total_rows_query "SELECT COUNT(*) FROM records WHERE id >= ? AND id < ?", 2, 4

      expect(step.total_count).to eq(2)
    end
  end

  it "leaves aliases of quarantined destination IDs unmapped" do
    step_class.table_name :records
    step_class.store_mapped_ids true
    discourse_db = instance_double(Migrations::Importer::DiscourseDB)
    allow(discourse_db).to receive(:query_array).with(
      "SELECT id FROM records WHERE id IN ($1, $2)",
      10,
      11,
    ).and_return([11])
    @database.execute("ATTACH DATABASE ':memory:' AS mapped")
    @database.execute("CREATE TABLE mapped.ids (original_id, type, discourse_id)")
    copy_step = step_class.new(@database, discourse_db, nil, nil)
    copy_step.after_commit_of_skipped_rows(
      [{ original_id: "missing", id: 10 }, { original_id: "existing", id: 11 }],
    )

    expect(@database.query("SELECT original_id FROM mapped.ids").pluck(:original_id)).to eq(
      ["existing"],
    )
  end

  it "defers work until consumption and reports progress after each transformed or skipped row" do
    rows = step.fetch_rows
    expect(step.events).to be_empty

    rows.each { |row| step.events << [:consume, row] }

    marker = Migrations::Importer::DiscourseDB::SKIP_ROW_MARKER
    expect(step.events).to eq(
      [
        [:transform, 2],
        [:consume, { :id => 2, marker => true }],
        [:progress, 1],
        [:transform, 3],
        [:consume, { id: 30 }],
        [:progress, 0],
        [:transform, 4],
        [:consume, { :id => 4, marker => true }],
        [:progress, 1],
      ],
    )
  end

  it "stops at an early batch exit and leaves the database usable" do
    marker = Migrations::Importer::DiscourseDB::SKIP_ROW_MARKER
    expect(step.fetch_rows.each_slice(2).first).to eq([{ :id => 2, marker => true }, { id: 30 }])
    expect(step.events).to eq([[:transform, 2], [:progress, 1], [:transform, 3]])
    expect(@database.query_value("SELECT 42")).to eq(42)
    expect { @database.close }.not_to raise_error
  end

  it "propagates consumer errors and leaves the database usable" do
    expect { step.fetch_rows.each { raise "consumer failed" } }.to raise_error("consumer failed")
    expect(step.events).to eq([[:transform, 2]])
    expect { @database.close }.not_to raise_error
  end
end
