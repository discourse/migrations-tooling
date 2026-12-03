# frozen_string_literal: true

require "open3"

RSpec.describe MigrationsTooling do
  around do |example|
    Dir.mktmpdir do |root|
      @root = File.realpath(root)
      FileUtils.mkdir_p(File.join(@root, "config"))
      FileUtils.touch(File.join(@root, "config/application.rb"))
      FileUtils.mkdir_p(File.join(@root, "plugins"))
      @link = File.join(@root, "plugins", "migrations-tooling")
      File.symlink(described_class::PLUGIN_ROOT, @link)
      example.run
    end
  end

  # The lookup depends on how the process loaded the plugin, so each case runs
  # in a process of its own.
  def run_ruby(*args, env: {})
    env = { "DISCO_STANDALONE" => nil, "DISCOURSE_ROOT" => nil }.merge(env)
    output, status = Open3.capture2e(env, RbConfig.ruby, *args)
    expect(status).to be_success, output
    output.chomp
  end

  let(:print_root) { "require ARGV[0]; puts MigrationsTooling.discourse_root.inspect" }
  let(:plugin_gemfile) { File.join(described_class::PLUGIN_ROOT, "Gemfile") }

  it "finds the host when core loads the register file through the symlink" do
    output =
      run_ruby(
        "-e",
        print_root,
        File.join(@link, "disco/register.rb"),
        env: {
          "BUNDLE_GEMFILE" => plugin_gemfile,
        },
      )

    expect(output).to eq(@root.inspect)
  end

  it "doesn't take a directory for the host just because the plugin is linked there" do
    output =
      run_ruby("-e", print_root, File.join(described_class::PLUGIN_ROOT, "disco/register.rb"))

    expect(output).not_to eq(@root.inspect)
  end

  it "hands the host launcher the host Gemfile when bin/disco runs through the symlink" do
    FileUtils.mkdir_p(File.join(@root, "script"))
    launcher = File.join(@root, "script/disco")
    File.write(launcher, "#!/bin/sh\nprintenv BUNDLE_GEMFILE\n")
    File.chmod(0o755, launcher)

    output = run_ruby(File.join(@link, "bin/disco"), env: { "BUNDLE_GEMFILE" => plugin_gemfile })

    expect(output).to eq(File.join(@root, "Gemfile"))
  end

  it "uses DISCOURSE_ROOT when the plugin runs from its own checkout" do
    script = File.join(described_class::PLUGIN_ROOT, "disco/register.rb")

    expect(run_ruby("-e", print_root, script, env: { "DISCOURSE_ROOT" => @root })).to eq(
      @root.inspect,
    )
    expect(
      run_ruby(
        "-e",
        print_root,
        script,
        env: {
          "DISCOURSE_ROOT" => @root,
          "DISCO_STANDALONE" => "1",
        },
      ),
    ).to eq("nil")
  end
end
