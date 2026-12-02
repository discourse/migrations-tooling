# frozen_string_literal: true

# Shared helpers for the fork benchmarks in this directory. A benchmark script
# runs against whichever checkout `BUNDLE_GEMFILE` points at, so `rounds.rb`
# can run the same script against `main` and a branch and compare them.
#
# Each script writes one JSON line with its numbers to `BENCH_OUT` (or stdout
# when it isn't set), so the run's own progress output doesn't get in the way.

require "bundler/setup"
require "json"
require "tmpdir"
require "migrations-converters"

module ForkBenchmark
  def self.setup
    # Only needed by the Discourse converter, which builds its markdown engine
    # from core's sources.
    Migrations.host_app_root = ENV["DISCOURSE_ROOT"]
    Migrations.enable_i18n
    Migrations.apply_global_config
    RubyVM::YJIT.enable if defined?(RubyVM::YJIT)
  end

  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def self.report(values)
    line = JSON.generate({ revision: ENV.fetch("BENCH_REVISION", "unknown"), **values })
    if (path = ENV["BENCH_OUT"])
      File.write(path, "#{line}\n", mode: "a")
    else
      puts line
    end
  end

  def self.median(values)
    sorted = values.sort
    return nil if sorted.empty?
    middle = sorted.size / 2
    sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
  end

  def self.percentile(values, fraction)
    sorted = values.sort
    sorted[((sorted.size - 1) * fraction).round]
  end

  # @return [Hash{String => Float}] the smaps_rollup fields in MB
  def self.smaps(pid = Process.pid)
    File
      .read("/proc/#{pid}/smaps_rollup")
      .scan(/^(\w+):\s+(\d+) kB/)
      .to_h { |key, kb| [key, kb.to_i / 1024.0] }
  rescue Errno::ENOENT, Errno::ESRCH, Errno::EACCES
    {}
  end

  def self.private_mb(stats)
    stats.fetch("Private_Clean", 0) + stats.fetch("Private_Dirty", 0)
  end

  # Every live process below `root`, found through the parent pids in /proc.
  def self.descendants(root)
    parents = {}
    Dir
      .glob("/proc/[0-9]*/stat")
      .each do |path|
        fields = File.read(path).split(") ").last.split
        parents[File.basename(File.dirname(path)).to_i] = fields[1].to_i
      rescue Errno::ENOENT, Errno::ESRCH
        next
      end

    found = []
    frontier = [root]
    until frontier.empty?
      parent = frontier.shift
      children = parents.select { |_pid, ppid| ppid == parent }.keys
      found.concat(children)
      frontier.concat(children)
    end
    found
  end

  # Samples the total Pss of a process tree on a background thread and keeps
  # the peak. Start it only after the run started its workers' parent, so the
  # thread doesn't exist when anything forks from the run.
  class TreeSampler
    attr_reader :peak_pss, :peak_processes

    def initialize(root = Process.pid, interval: 0.1)
      @root = root
      @interval = interval
      @peak_pss = 0.0
      @peak_processes = 0
      @running = true
      @thread = Thread.new { sample while @running }
    end

    def stop
      @running = false
      @thread.join
      self
    end

    private

    def sample
      pids = [@root, *ForkBenchmark.descendants(@root)]
      total = pids.sum { |pid| ForkBenchmark.smaps(pid).fetch("Pss", 0) }
      @peak_pss = total if total > @peak_pss
      @peak_processes = pids.size if pids.size > @peak_processes
      sleep @interval
    end
  end

  # Records when each step's coordinator starts and how long it runs, in the
  # run process. Works on every revision, because `StepCoordinator#run` and
  # `#step_class` exist on all of them.
  module CoordinatorTimes
    @mutex = Mutex.new
    @starts = {}
    @durations = {}

    class << self
      attr_reader :starts, :durations

      def record(title, started, finished)
        @mutex.synchronize do
          @starts[title] = started
          @durations[title] = finished - started
        end
      end
    end

    def run
      started = ForkBenchmark.now
      begin
        super
      ensure
        CoordinatorTimes.record(step_class.title, started, ForkBenchmark.now)
      end
    end
  end
  Migrations::Conversion::StepCoordinator.prepend(CoordinatorTimes)

  # Settings for the Discourse converter against a local source database.
  def self.discourse_settings(db_path, source_db)
    {
      intermediate_db: {
        path: db_path,
      },
      source_db: {
        host: ENV.fetch("PGHOST", "/var/run/postgresql"),
        dbname: source_db,
      },
      categories: {
        map_seeded_categories: true,
      },
    }
  end

  # Points the markdown engine at another bundle cache directory, for a
  # cold-cache run that doesn't throw away the real cache.
  def self.use_bundle_cache_dir(dir)
    bundle = Migrations::Converters::MarkdownEngine::Bundle
    bundle.singleton_class.prepend(
      Module.new do
        define_method(:load_or_build) { |cache_dir: nil| super(cache_dir: cache_dir || dir) }
      end,
    )
  end

  def self.bundle_cache_warm?(dir = nil)
    dir ||= File.join(ENV.fetch("DISCOURSE_ROOT"), "tmp", "migrations")
    Dir.glob(File.join(dir, "markdown-engine-bundle-*.json")).any?
  end
end
