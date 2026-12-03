# frozen_string_literal: true

def reset_memoization(instance, *variables)
  variables.each do |var|
    instance.remove_instance_variable(var) if instance.instance_variable_defined?(var)
  end
end

def fixture_root
  @fixture_root ||= File.join(Migrations.root_path, "spec", "support", "fixtures")
end

# Tears down a constant a test defined on `Object`. `Module#remove_const` is
# private by design, so this helper is the one sanctioned spot that reaches for
# it via `send`.
def remove_test_const(name)
  Object.send(:remove_const, name) # rubocop:disable Style/Send
end

def process_gone?(pid)
  Process.kill(0, pid)
  false
rescue Errno::ESRCH
  true
end

# What the process's open descriptors point at (Linux only).
def descriptor_targets
  Dir
    .children("/proc/self/fd")
    .filter_map do |fd|
      File.readlink("/proc/self/fd/#{fd}")
    rescue Errno::ENOENT
      nil
    end
end

# Fails the block with `Timeout::Error` after `seconds`. Unlike `Timeout.timeout`
# it leaves no thread behind, so a later example can still start a fork server
# (which refuses to fork while another thread runs).
def with_deadline(seconds)
  waiting = Thread.current
  watchdog =
    Thread.new do
      sleep seconds
      waiting.raise(Timeout::Error, "took longer than #{seconds} seconds")
    end
  yield
ensure
  watchdog&.kill
  watchdog&.join
end
