# frozen_string_literal: true

module MigrationsTooling
  PLUGIN_ROOT = File.expand_path("..", __dir__)

  # The Discourse install the plugin sits in (`<root>/plugins/<plugin>`), or nil
  # when it runs on its own. `DISCO_STANDALONE=1` forces standalone.
  def self.discourse_root
    return if ENV["DISCO_STANDALONE"] == "1"

    explicit_root = ENV["DISCOURSE_ROOT"]
    return File.expand_path(explicit_root) if application_root?(explicit_root)

    # script/disco sets BUNDLE_GEMFILE to core's Gemfile before loading plugins.
    # Check membership too, since Bundler may be running a different application.
    if (gemfile = ENV["BUNDLE_GEMFILE"])
      root = File.dirname(File.expand_path(gemfile))
      if application_root?(root) &&
           Dir
             .glob(File.join(root, "plugins", "*"))
             .any? { |dir| File.identical?(dir, PLUGIN_ROOT) }
        return root
      end
    end

    # $PROGRAM_NAME keeps the symlink when the plugin launcher is invoked by
    # path. __dir__ has already resolved it by the time this file loads.
    launcher_root = File.expand_path("../..", File.expand_path($PROGRAM_NAME))
    plugin_root = File.identical?(launcher_root, PLUGIN_ROOT) ? launcher_root : PLUGIN_ROOT
    plugins_dir = File.dirname(plugin_root)
    root = File.dirname(plugins_dir)
    root if File.basename(plugins_dir) == "plugins" && application_root?(root)
  end

  def self.application_root?(path)
    path && !path.empty? && File.file?(File.join(path, "config", "application.rb"))
  end
  private_class_method :application_root?
end
