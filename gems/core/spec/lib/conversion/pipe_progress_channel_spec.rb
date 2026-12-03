# frozen_string_literal: true

RSpec.describe Migrations::Conversion::PipeProgressChannel do
  subject(:channel) { described_class.new(io, index: 3) }

  let(:io) { StringIO.new }

  def sent
    Migrations::ForkServer.parse(io.string)
  end

  # The channel owns what is in its lines in both directions, so pin it with
  # round-trips: whatever the writer emits, `.decode` reads back.
  it "round-trips a progress batch" do
    channel.report_progress(progress: 25, warnings: 1, errors: 2)

    expect(sent.index).to eq(3)
    expect(described_class.decode(sent)).to eq([:progress, 25, 1, 2])
  end

  it "round-trips a result as one line, embedded newlines included" do
    channel.report_result("hosts" => { "evil.example\ncom" => 3 })

    expect(io.string.lines.count).to eq(1)
    expect(sent.index).to eq(3)
    expect(described_class.decode(sent)).to eq(
      [:result, { "hosts" => { "evil.example\ncom" => 3 } }],
    )
  end

  it "decodes a tag that isn't its own to nil" do
    expect(described_class.decode(Migrations::ForkServer.parse("z 0 whatever\n"))).to be_nil
  end
end
