# frozen_string_literal: true

module MigrationsTooling
  PLUGIN_ROOT = File.expand_path("..", __dir__)

  # Remembers the plugin directory from the path one of its entry files
  # (`bin/disco`, `disco/register.rb`) was loaded by. Their `__FILE__` keeps a
  # symlink in `plugins/`, which `__dir__` and `require_relative` resolve. The
  # first caller wins, because files it loads only see the resolved path.
  def self.loaded_through(file)
    @loaded_root ||= File.expand_path("../..", file)
  end

  # The Discourse install the plugin sits in (`<root>/plugins/<plugin>`), or nil
  # when it runs on its own. `DISCOURSE_ROOT` names the install when the plugin
  # runs from a checkout outside of it. `DISCO_STANDALONE=1` forces standalone.
  def self.discourse_root
    return if ENV["DISCO_STANDALONE"] == "1"

    explicit_root = ENV["DISCOURSE_ROOT"]
    return File.expand_path(explicit_root) if application_root?(explicit_root)

    plugins_dir = File.dirname(@loaded_root || PLUGIN_ROOT)
    return if File.basename(plugins_dir) != "plugins"

    root = File.dirname(plugins_dir)
    root if application_root?(root)
  end

  def self.application_root?(path)
    path && !path.empty? && File.file?(File.join(path, "config", "application.rb"))
  end
  private_class_method :application_root?
end
