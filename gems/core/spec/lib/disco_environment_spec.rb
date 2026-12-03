# frozen_string_literal: true

require "open3"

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

  it "hands the linked launcher the host Gemfile even when Bundler selected the plugin" do
    FileUtils.mkdir_p(File.join(@root, "script"))
    launcher = File.join(@root, "script/disco")
    File.write(launcher, "#!/bin/sh\nprintenv BUNDLE_GEMFILE\n")
    File.chmod(0o755, launcher)
    output, status =
      Open3.capture2e(
        {
          "BUNDLE_GEMFILE" => File.join(described_class::PLUGIN_ROOT, "Gemfile"),
          "DISCO_STANDALONE" => nil,
          "DISCOURSE_ROOT" => nil,
        },
        RbConfig.ruby,
        File.join(@link, "bin/disco"),
      )

    expect(status).to be_success, output
    expect(output.chomp).to eq(File.join(@root, "Gemfile"))
  end

  it "lets standalone mode override the explicit host" do
    allow(ENV).to receive(:[]).with("DISCOURSE_ROOT").and_return(@root)
    expect(described_class.discourse_root).to eq(@root)
    allow(ENV).to receive(:[]).with("DISCO_STANDALONE").and_return("1")
    expect(described_class.discourse_root).to be_nil
  end
end
