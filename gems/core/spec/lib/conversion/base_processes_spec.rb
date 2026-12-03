# frozen_string_literal: true

# Runs a whole conversion in its own Ruby process, so the spec can interrupt it
# and see exactly what reaches its stdout and stderr.
RSpec.describe Migrations::Conversion::Base do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  # A converter with one partitioned step whose workers print a line, then wait
  # to be interrupted when SLEEP is set.
  let(:script) { <<~'RUBY' }
    require "migrations-core"
    Migrations.enable_i18n

    module ProcessSpecConverter
      class Converter < Migrations::Conversion::Base
      end

      class Waiting < Migrations::Conversion::Step
        source do
          partition_by :id, from: "items"

          def partition_boundaries(count)
            (0...count).to_a
          end

          def items
            [chunk.first]
          end
        end

        processor do
          def process(item)
            puts "worker output #{item}"
            $stdout.flush
            return unless ENV["SLEEP"]

            File.write(File.join(ENV.fetch("SPEC_DIR"), "worker-#{Process.pid}"), "")
            sleep
          end
        end
      end
    end

    # Sits in the buffer when the server forks.
    print "buffered before the run "
    settings = { intermediate_db: { path: File.join(ENV.fetch("SPEC_DIR"), "run.db") } }
    ProcessSpecConverter::Converter.new(settings).run(max_parallel_steps: 3)
  RUBY

  def start_run(env = {})
    script_path = File.join(@dir, "run.rb")
    File.write(script_path, script)
    @out = File.join(@dir, "out")
    @err = File.join(@dir, "err")
    # Its own process group, like a terminal's foreground job.
    Process.spawn(
      { "SPEC_DIR" => @dir, **env },
      RbConfig.ruby,
      script_path,
      out: @out,
      err: @err,
      pgroup: true,
    )
  end

  def wait_for(pid, seconds)
    with_deadline(seconds) { Process.wait2(pid).last }
  rescue Timeout::Error
    Process.kill("KILL", -pid)
    raise
  end

  it "prints the run's output once and the workers' output where the run's goes" do
    status = wait_for(start_run, 60)

    expect(status).to be_success
    output = File.read(@out)
    expect(output.scan("buffered before the run").size).to eq(1)
    expect(output.scan(/worker output \d+/).size).to be >= 2
  end

  it "stops everything on Ctrl-C and exits like today, without backtraces from the workers" do
    pid = start_run("SLEEP" => "1")
    with_deadline(60) { sleep 0.05 until Dir.glob(File.join(@dir, "worker-*")).size >= 2 }
    workers = Dir.glob(File.join(@dir, "worker-*")).map { |path| path[/\d+\z/].to_i }

    Process.kill("INT", -pid)
    status = wait_for(pid, 30)

    expect(status.exitstatus).to eq(130)
    errors = File.read(@err)
    expect(errors).to include(I18n.t("cli.aborted"))
    expect(errors).not_to include("Interrupt")
    expect(workers.map { |worker| process_gone?(worker) }).to all(be(true))
  end

  it "stops the workers when only the run process gets SIGTERM" do
    pid = start_run("SLEEP" => "1")
    with_deadline(60) { sleep 0.05 until Dir.glob(File.join(@dir, "worker-*")).size >= 2 }
    workers = Dir.glob(File.join(@dir, "worker-*")).map { |path| path[/\d+\z/].to_i }

    Process.kill("TERM", pid)
    status = wait_for(pid, 30)

    expect(status.exitstatus).to eq(130)
    expect(File.read(@err)).to include(I18n.t("cli.aborted"))
    expect(workers.map { |worker| process_gone?(worker) }).to all(be(true))
  end
end
