# frozen_string_literal: true

require "timeout"

RSpec.describe Migrations::ForkServer do
  # Each request names what the job does. Runs in the job process.
  let(:handler) do
    lambda do |request, connection|
      case request[:do]
      when "echo_size"
        connection.write(described_class.frame("o", 0, "size #{request[:data].bytesize}"))
      when "raise"
        raise ArgumentError, "bad request"
      when "exit"
        exit(request[:code])
      when "pid_then_sleep"
        connection.write(described_class.frame("o", 0, Process.pid))
        sleep
      when "kill_server"
        Process.kill("KILL", Process.ppid)
        connection.write(described_class.frame("o", 0, "killed"))
      when "workers"
        described_class.run_workers(request[:workers].size, connection) do |index, output|
          case request[:workers][index]
          when "big_line"
            output.write(described_class.frame("o", index, "x" * 3_000_000))
          when "partial"
            output.write("r 0 [1,")
          when "pid_then_sleep"
            output.write(described_class.frame("o", index, Process.pid))
            sleep
          when "exit_3"
            exit!(3)
          end
        end
      end
    end
  end

  def start_server
    @server = described_class.start(handler:)
  end

  after { @server&.stop }

  def read_all(job)
    messages = []
    job.each { |message| messages << message }
    messages
  end

  it "refuses to fork while another thread runs, naming it" do
    thread = Thread.new { sleep }
    thread.name = "busy helper"

    expect { described_class.start(handler:) }.to raise_error(described_class::Error, /busy helper/)
  ensure
    thread.kill
    thread.join
  end

  it "returns from a large request when the server can't fork the job" do
    run_pid = Process.pid
    allow(Process).to receive(:fork).and_wrap_original do |original, &block|
      raise Errno::EAGAIN, "fork" if Process.pid != run_pid
      original.call(&block)
    end
    start_server

    job = with_deadline(10) { @server.start_job(do: "echo_size", data: "y" * 2_000_000) }
    expect(with_deadline(10) { read_all(job) }).to eq([])
    expect(job.error).to be_a(Errno::EAGAIN)
    expect(job.status).to eq("not started")
  ensure
    job&.close
  end

  it "gives each of two jobs that end at the same time its own status" do
    start_server
    jobs = [3, 4].map { |code| @server.start_job(do: "exit", code:) }
    sleep 0.5 # both have ended before the run reads anything

    statuses = with_deadline(10) { jobs.reverse.map { |job| read_all(job) && job.status } }
    expect(statuses).to eq(["exit 4", "exit 3"])
  ensure
    jobs&.each(&:close)
  end

  it "carries a request of several megabytes" do
    start_server
    job = @server.start_job(do: "echo_size", data: "y" * 5_000_000)

    with_deadline(10) { expect(read_all(job).map(&:payload)).to eq(["size 5000000"]) }
    expect(job.status).to eq("exit 0")
  ensure
    job&.close
  end

  it "reports a job's error with its class and message" do
    start_server
    job = @server.start_job(do: "raise")

    with_deadline(10) { read_all(job) }
    expect(job.error).to be_a(ArgumentError)
    expect(job.error.message).to eq("bad request")
    expect(job.status).to eq("exit 1")
  ensure
    job&.close
  end

  it "reports a worker that ended early, and stops its sibling when the run gives up" do
    start_server
    job = @server.start_job(do: "workers", workers: %w[pid_then_sleep exit_3])

    sibling = first_exit = nil
    with_deadline(10) do
      job.each do |message|
        message.is_a?(described_class::Message) ?
          sibling = message.payload.to_i :
          first_exit = message
        break if sibling && first_exit
      end
    end
    expect(first_exit.index).to eq(1)
    expect(first_exit.status).to eq("exit 3")

    # Closing the connection is how a coordinator gives up.
    job.close
    with_deadline(10) { sleep 0.01 until process_gone?(sibling) }
  end

  it "stops a running job's workers before `stop` returns" do
    start_server
    job = @server.start_job(do: "workers", workers: %w[pid_then_sleep pid_then_sleep])
    workers = []
    with_deadline(10) do
      job.each do |message|
        workers << message.payload.to_i
        break if workers.size == 2
      end
    end

    @server.stop

    expect(workers.map { |pid| process_gone?(pid) }).to eq([true, true])
  ensure
    job&.close
  end

  it "reports a worker that got a signal as that signal" do
    start_server
    job = @server.start_job(do: "workers", workers: %w[pid_then_sleep exit_3])
    exits = []
    with_deadline(10) do
      job.each do |message|
        if message.is_a?(described_class::Message)
          Process.kill("TERM", message.payload.to_i)
        else
          exits << message
        end
      end
    end

    expect(exits.to_h { |worker| [worker.index, worker.status] }).to eq(
      0 => "SIGTERM",
      1 => "exit 3",
    )
  ensure
    job&.close
  end

  it "forwards two multi-megabyte lines from workers to a slow reader" do
    start_server
    job = @server.start_job(do: "workers", workers: %w[big_line big_line])
    sleep 0.5 # both workers fill their pipes before anyone reads

    lines = with_deadline(20) { read_all(job) }
    expect(lines.grep(described_class::Message).map { |m| m.payload.bytesize }).to eq(
      [3_000_000] * 2,
    )
    expect(lines.grep(described_class::Job::WorkerExit).map(&:status)).to eq(["exit 0", "exit 0"])
  ensure
    job&.close
  end

  it "flags a worker whose output ends in the middle of a line" do
    start_server
    job = @server.start_job(do: "workers", workers: %w[partial partial])

    exits = with_deadline(10) { read_all(job) }
    expect(exits.map(&:partial)).to eq([true, true])
  ensure
    job&.close
  end

  it "fails a job's status when the server died before reporting it" do
    start_server
    job = @server.start_job(do: "kill_server")

    with_deadline(10) do
      expect(read_all(job).map(&:payload)).to eq(["killed"])
      expect { job.status }.to raise_error(described_class::Error, /fork server is gone/)
    end
    expect { @server.start_job(do: "echo_size", data: "") }.to raise_error(
      described_class::Error,
      /fork server is gone/,
    )
  ensure
    job&.close
  end

  it "reports a job that was killed" do
    start_server
    job = @server.start_job(do: "pid_then_sleep")
    job_pid = with_deadline(10) { job.each { |message| break message.payload.to_i } }

    Process.kill("KILL", job_pid)

    with_deadline(10) { read_all(job) }
    expect(job.status).to eq("SIGKILL")
  ensure
    job&.close
  end
end
