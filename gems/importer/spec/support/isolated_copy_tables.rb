# frozen_string_literal: true

RSpec.shared_context "with isolated COPY tables" do
  let(:destination) { Migrations::Importer::DiscourseDB.new }
  let(:progress) { instance_double(MiniProgress::Reporter::Progress, update: nil) }
  let(:reporter) { instance_double(MiniProgress::Reporter::StepHandle, notice: nil) }

  around do |example|
    Dir.mktmpdir do |dir|
      path = File.join(dir, "intermediate.db")
      mappings = File.join(dir, "mappings.db")
      Migrations::Database.migrate(
        path,
        migrations_path: Migrations::Database::INTERMEDIATE_DB_SCHEMA_PATH,
      )
      Migrations::Database.migrate(
        mappings,
        migrations_path: Migrations::Database::MAPPINGS_DB_SCHEMA_PATH,
      )
      Migrations::Database.connect(path) do |db|
        db.attach_database(mappings, name: "mapped")
        @source = db
        example.run
      end
    end
  end

  before { allow(reporter).to receive(:with_progress).and_yield(progress) }
  after { destination.close }

  # COPY uses a separate PostgreSQL session from Rails' test transaction.
  # Shadow each writable table, including its ID sequence, in that session.
  def isolate_table(table)
    destination.query_array("CREATE TEMP TABLE #{table} (LIKE public.#{table} INCLUDING ALL)").to_a
    destination.query_array("CREATE TEMP SEQUENCE #{table}_test_ids OWNED BY #{table}.id").to_a
    destination.query_array(
      "ALTER TABLE #{table} ALTER COLUMN id SET DEFAULT nextval('#{table}_test_ids')",
    ).to_a
  end

  def run_step(klass)
    shared = Migrations::Importer::SharedData.new(destination)
    step = klass.new(@source, destination, shared, {})
    step.reporter = reporter
    step.execute
  end
end
