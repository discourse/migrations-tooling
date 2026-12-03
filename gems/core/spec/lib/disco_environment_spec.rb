# frozen_string_literal: true

RSpec.describe MigrationsTooling do
  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      FileUtils.mkdir_p(File.join(root, "config"))
      FileUtils.touch(File.join(root, "config/application.rb"))
      FileUtils.mkdir_p(File.join(root, "plugins"))
      @link = File.join(root, "plugins", "migrations-tooling")
      File.symlink(described_class::PLUGIN_ROOT, @link)
      example.run
    end
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    %w[DISCOURSE_ROOT DISCO_STANDALONE BUNDLE_GEMFILE].each do |key|
      allow(ENV).to receive(:[]).with(key).and_return(nil)
    end
  end

  it "recognizes a host launcher using its Gemfile and linked plugin" do
    allow(ENV).to receive(:[]).with("BUNDLE_GEMFILE").and_return(File.join(@root, "Gemfile"))
    expect(described_class.discourse_root).to eq(@root)
    File.unlink(@link)
    expect(described_class.discourse_root).not_to eq(@root)
  end

  it "finds the host when invoking bin/disco through its symlink" do
    original = $PROGRAM_NAME
    $PROGRAM_NAME = File.join(@link, "bin/disco")
    expect(described_class.discourse_root).to eq(@root)
  ensure
    $PROGRAM_NAME = original
  end

  it "lets standalone mode override the explicit host" do
    allow(ENV).to receive(:[]).with("DISCOURSE_ROOT").and_return(@root)
    expect(described_class.discourse_root).to eq(@root)
    allow(ENV).to receive(:[]).with("DISCO_STANDALONE").and_return("1")
    expect(described_class.discourse_root).to be_nil
  end
end
