# frozen_string_literal: true

RSpec.describe Migrations::Converters::Adapter::Postgres do
  def create_adapter(settings = {})
    adapter = described_class.new(settings)
    yield adapter
  ensure
    adapter&.close
  end

  context "with a stubbed connection" do
    let(:connection) { instance_double(PG::Connection) }

    before do
      allow(PG::Connection).to receive(:new).and_return(connection)
      allow(PG::BasicTypeMapForResults).to receive(:new).with(connection).and_return(
        instance_double(PG::BasicTypeMapForResults),
      )

      allow(connection).to receive(:type_map_for_results=)
      allow(connection).to receive(:field_name_type=)
      allow(connection).to receive(:exec)
      allow(connection).to receive(:finished?).and_return(false)
      allow(connection).to receive(:finish)
      allow(connection).to receive(:db).and_return("source")
      allow(connection).to receive(:quote_ident) { |id| %("#{id}") }
      allow(connection).to receive(:escape_string) { |str| str }
    end

    it "keeps the process from forking while it is open" do
      create_adapter do |adapter|
        expect { Migrations::ForkServer.check_fork_safety! }.to raise_error(
          Migrations::ForkServer::Error,
          /PostgreSQL database source/,
        )
        adapter.close
        expect { Migrations::ForkServer.check_fork_safety! }.not_to raise_error
      end
    end

    it "closes the connection and counts nothing when configuring it fails" do
      allow(connection).to receive(:exec).and_raise(PG::Error, "no such setting")

      expect { described_class.new({}) }.to raise_error(PG::Error)
      expect(connection).to have_received(:finish)
      expect { Migrations::ForkServer.check_fork_safety! }.not_to raise_error
    end

    it "implements the whole PartitionSource interface" do
      create_adapter do |adapter|
        expect(Migrations::Conversion::PartitionSource.missing_from(adapter)).to be_empty
      end
    end

    describe "#partition_bounds" do
      it "returns the key's min and max" do
        allow(connection).to receive(:exec).with(/MIN\(topic_id\)/).and_return(
          [{ min: 0, max: 99 }],
        )
        create_adapter do |adapter|
          expect(adapter.partition_bounds(:topic_id, "topic_users", "user_id > 0")).to eq([0, 99])
        end
      end
    end

    describe "#estimated_row_count" do
      it "reads the planner's row estimate" do
        allow(connection).to receive(:exec).with(/reltuples/).and_return([{ reltuples: 1234 }])
        create_adapter { |adapter| expect(adapter.estimated_row_count("things")).to eq(1234) }
      end
    end

    describe "#boundaries_by_scan" do
      it "returns each bucket's first value" do
        create_adapter do |adapter|
          allow(adapter).to receive(:query).and_return([{ id: 0 }, { id: 50 }])
          expect(adapter.boundaries_by_scan(:id, "things", nil, 2)).to eq([0, 50])
        end
      end

      it "returns a tuple per bucket for a composite key" do
        create_adapter do |adapter|
          allow(adapter).to receive(:query).and_return(
            [{ topic_id: 1, user_id: 10 }, { topic_id: 2, user_id: 5 }],
          )
          expect(adapter.boundaries_by_scan(%i[topic_id user_id], "topic_users", nil, 2)).to eq(
            [[1, 10], [2, 5]],
          )
        end
      end

      it "drops duplicate boundaries from buckets that share a value" do
        create_adapter do |adapter|
          allow(adapter).to receive(:query).and_return([{ id: 5 }, { id: 5 }])
          expect(adapter.boundaries_by_scan(:id, "things", nil, 2)).to eq([5])
        end
      end
    end

    describe "#chunk_filter" do
      def chunk(lower, upper, base: "user_id > 0")
        create_adapter { |adapter| adapter.chunk_filter(:topic_id, lower, upper, base:) }
      end

      it "limits to a half-open numeric range, AND-ed with the base" do
        expect(chunk(25, 50)).to eq("user_id > 0 AND topic_id >= 25 AND topic_id < 50")
      end

      it "drops the upper bound for an open-ended chunk" do
        expect(chunk(75, nil)).to eq("user_id > 0 AND topic_id >= 75")
      end

      it "is just the base filter when there's no chunk" do
        expect(chunk(nil, nil)).to eq("user_id > 0")
      end

      it "is just the chunk conditions when there's no base" do
        create_adapter do |adapter|
          expect(adapter.chunk_filter(:topic_id, 25, 50)).to eq("topic_id >= 25 AND topic_id < 50")
        end
      end

      it "quotes a text key (UUID, etc.)" do
        create_adapter do |adapter|
          expect(adapter.chunk_filter(:id, "uuid-a", "uuid-b")).to eq(
            "id >= 'uuid-a' AND id < 'uuid-b'",
          )
        end
      end

      it "compares a composite key as a row value" do
        create_adapter do |adapter|
          expect(
            adapter.chunk_filter(%i[topic_id user_id], [1, 10], [2, 5], base: "user_id > 0"),
          ).to eq("user_id > 0 AND (topic_id, user_id) >= (1, 10) AND (topic_id, user_id) < (2, 5)")
        end
      end

      it "leaves the upper off for an open-ended composite chunk" do
        create_adapter do |adapter|
          expect(adapter.chunk_filter(%i[topic_id user_id], [2, 5], nil)).to eq(
            "(topic_id, user_id) >= (2, 5)",
          )
        end
      end
    end

    describe "#select_all and #count_all" do
      it "selects all rows from a quoted table" do
        create_adapter do |adapter|
          allow(adapter).to receive(:query).with('SELECT * FROM "things" WHERE active').and_return(
            [:row],
          )
          expect(adapter.select_all("things", where: "active")).to eq([:row])
        end
      end

      it "counts rows in a quoted table" do
        create_adapter do |adapter|
          allow(adapter).to receive(:count).with(
            'SELECT COUNT(*) FROM "things" WHERE active',
          ).and_return(7)
          expect(adapter.count_all("things", where: "active")).to eq(7)
        end
      end

      it "omits the WHERE clause when there's no filter" do
        create_adapter do |adapter|
          allow(adapter).to receive(:query).with('SELECT * FROM "things"').and_return([:row])
          expect(adapter.select_all("things")).to eq([:row])
        end
      end

      it "orders by the given key so the rows arrive sorted" do
        create_adapter do |adapter|
          allow(adapter).to receive(:query).with(
            'SELECT * FROM "things" WHERE active ORDER BY id',
          ).and_return([:row])
          expect(adapter.select_all("things", where: "active", order: :id)).to eq([:row])
        end
      end

      it "orders by every column of a composite key" do
        create_adapter do |adapter|
          allow(adapter).to receive(:query).with(
            'SELECT * FROM "things" ORDER BY topic_id, user_id',
          ).and_return([:row])
          expect(adapter.select_all("things", order: %i[topic_id user_id])).to eq([:row])
        end
      end
    end
  end
end
