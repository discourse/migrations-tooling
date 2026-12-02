# frozen_string_literal: true

# Runs the same small conversion many times in a row, forked, and compares
# every result with one inline (`--no-fork`) run using `compare_output.rb`.
# Reports how many runs failed, timed out or produced different output.
#
#   ruby gems/tooling/benchmarks/reliability.rb --runs 50 --checkout <path> \
#     --source discourse_development [--timeout 300]
#
# Needs DISCOURSE_ROOT for the Discourse converter.

require "json"
require "optparse"
require "fileutils"
require "tmpdir"
require "timeout"

options = { runs: 50, timeout: 300, checkout: Dir.pwd, source: "discourse_development" }
OptionParser
  .new do |parser|
    parser.on("--runs N", Integer) { |value| options[:runs] = value }
    parser.on("--timeout SECONDS", Integer) { |value| options[:timeout] = value }
    parser.on("--checkout PATH") { |value| options[:checkout] = File.expand_path(value) }
    parser.on("--source NAME") { |value| options[:source] = value }
  end
  .parse!

RUNNER = File.join(__dir__, "converter_run.rb")
COMPARE = File.join(__dir__, "compare_output.rb")

# @return [Symbol] :ok, :failed or :timeout
def convert(options, db_path, log_path, no_fork: false)
  env = {
    "BUNDLE_GEMFILE" => File.join(options[:checkout], "Gemfile"),
    "SOURCE_DB" => options[:source],
    "OUT_DB" => db_path,
    "NO_FORK" => no_fork ? "1" : "0",
    "NO_SAMPLER" => "1",
  }
  # Its own process group, so a hanging run can be killed with all its children.
  pid = Process.spawn(env, RbConfig.ruby, RUNNER, out: log_path, err: log_path, pgroup: true)
  begin
    Timeout.timeout(options[:timeout]) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("KILL", -pid)
    Process.wait(pid)
    return :timeout
  end
  return :failed unless $?.success?
  JSON.parse(File.readlines(log_path).last)["error"] ? :failed : :ok
rescue JSON::ParserError
  :failed
end

dir = Dir.mktmpdir("reliability")
begin
  inline_db = File.join(dir, "inline.db")
  if convert(options, inline_db, File.join(dir, "inline.log"), no_fork: true) != :ok
    abort "the inline run failed"
  end

  outcomes = Hash.new(0)
  options[:runs].times do |index|
    db = File.join(dir, "forked.db")
    log = File.join(dir, "run-#{index + 1}.log")
    outcome = convert(options, db, log)
    if outcome == :ok
      same = system(RbConfig.ruby, COMPARE, inline_db, db, out: File::NULL)
      outcome = :different unless same
    end
    outcomes[outcome] += 1
    warn "run #{index + 1}: #{outcome}#{" (log kept in #{log})" if outcome != :ok}"
    File.delete(log) if outcome == :ok
  end

  puts JSON.generate(source: options[:source], runs: options[:runs], **outcomes)
  # Keep the logs of failed runs for a look.
  FileUtils.rm_rf(dir) if outcomes.keys == [:ok]
end
