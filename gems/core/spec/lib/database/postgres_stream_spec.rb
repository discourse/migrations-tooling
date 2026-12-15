# frozen_string_literal: true

require "pg"

RSpec.describe Migrations::Database::PostgresStream, :postgres do
  let(:connection) do
    PG::Connection
      .new(dbname: ENV.fetch("MIGRATIONS_POSTGRES_DB"))
      .tap do |connection|
        connection.type_map_for_results = PG::BasicTypeMapForResults.new(connection)
        connection.field_name_type = :symbol
      end
  end

  after { connection.finish }

  def next_value
    connection.exec("SELECT 42").getvalue(0, 0)
  end

  it "yields hashes, arrays, or single values" do
    sql = "SELECT i, i * 2 AS double FROM generate_series(1, 2) AS s(i)"

    expect(described_class.new(connection, sql).to_a).to eq(
      [{ i: 1, double: 2 }, { i: 2, double: 4 }],
    )
    expect(described_class.new(connection, sql, arrays: true).to_a).to eq([[1, 2], [2, 4]])
    expect(described_class.new(connection, "SELECT $1::int", [7], arrays: true).to_a).to eq([7])
    expect(next_value).to eq(42)
  end

  it "reports the column count before any row is read" do
    stream = described_class.new(connection, "SELECT 1, 2, 3 WHERE false", arrays: true)

    expect(stream.column_count).to eq(3)
    expect(stream.to_a).to eq([])
    expect(next_value).to eq(42)
  end

  it "raises a failing query right away and keeps the connection usable" do
    expect { described_class.new(connection, "SELECT * FROM no_such_table") }.to raise_error(
      PG::UndefinedTable,
    )
    expect(next_value).to eq(42)
  end

  it "cancels the query instead of reading the remaining rows when it stops early" do
    endless = "SELECT generate_series(1, 1000000000)"

    Timeout.timeout(10) do
      described_class.new(connection, endless, arrays: true).each { break }
      expect(next_value).to eq(42)

      expect do
        described_class.new(connection, endless, arrays: true).each { raise "consumer failed" }
      end.to raise_error("consumer failed")
      expect(next_value).to eq(42)

      described_class.new(connection, endless, arrays: true).close
      expect(next_value).to eq(42)
    end
  end

  it "refuses a second read without touching a newer query" do
    consumed = described_class.new(connection, "SELECT 1", arrays: true)
    expect(consumed.to_a).to eq([1])
    newer = described_class.new(connection, "SELECT generate_series(2, 3)", arrays: true)

    expect { consumed.to_a }.to raise_error(described_class::ConsumedError)
    expect(newer.to_a).to eq([2, 3])
  end
end
