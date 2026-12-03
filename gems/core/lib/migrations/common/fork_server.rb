# frozen_string_literal: true

require "json"
require "socket"

module Migrations
  # Starts the worker processes of a run from one clean process, so no process
  # ever forks while another thread runs or a database connection is open.
  #
  # The run forks the server before it opens any database or starts a thread.
  # For each job (in the converter: one step) the run passes one end of a fresh
  # socket pair to the server, which forks a job process that keeps only that
  # connection. The job reads its request from it, runs the handler, and
  # may fork workers with {.run_workers}. Exits are reported on that connection
  # by the direct parent: the job reports its workers, the server the job.
  #
  # Everything a job sends back is a line `<tag> <worker index> <payload>`,
  # written with {.frame} and read with {.parse}. The tags `x` (a worker's
  # exit), `e` (the job's error) and `s` (the job's exit) belong to the server;
  # the handler picks its own for the rest.
  #
  # {.fork} doesn't see native threads (e.g. V8's) or connections that didn't
  # register with {.track}; `Migrator`'s raw Extralite handle is open only
  # during `Database.migrate`.
  #
  # Known limit: after a SIGKILL of the run, the server or a job, the processes
  # below it stop on a best-effort basis, when they next read or write a channel
  # whose other end is gone. There is no time bound: a process that loads shared
  # data or sits in a long query may run until that call returns. Normal exits
  # and Ctrl-C stop everything.
  class ForkServer
    class Error < StandardError
    end

    # How a process exited, as its parent reports it.
    SUCCESS = "exit 0"

    Message = Data.define(:tag, :index, :payload)

    @open = {}
    @open_mutex = Mutex.new

    class << self
      # Registers a connection that must not be open in a process that forks.
      # @param description [String] names it in the error
      def track(resource, description)
        @open_mutex.synchronize { @open[resource.object_id] = description }
      end

      def untrack(resource)
        @open_mutex.synchronize { @open.delete(resource.object_id) }
      end

      # @return [String] one line of a job's output
      def frame(tag, index, payload)
        "#{tag} #{index} #{payload}\n"
      end

      # @return [Message]
      def parse(line)
        tag, index, payload = line.chomp.split(" ", 3)
        Message.new(tag:, index: index.to_i, payload: payload.to_s)
      end

      # @return [String] `exit <code>`, `SIG<name>`, or `not started` for nil
      def describe(process_status)
        return "not started" unless process_status

        termsig = process_status.termsig
        termsig ? "SIG#{Signal.signame(termsig)}" : "exit #{process_status.exitstatus}"
      end

      # @raise [Error] naming the other threads or the open connections
      def check_fork_safety!
        threads = Thread.list - [Thread.current]
        if threads.any?
          names = threads.map { |thread| thread.name || thread.inspect }
          raise Error, "Can't fork while other threads run: #{names.join(", ")}"
        end
        open = @open_mutex.synchronize { @open.values }
        raise Error, "Can't fork with open connections: #{open.join(", ")}" if open.any?
      end

      # The only way the tooling forks. The child exits when the block returns,
      # without running the parent's `at_exit` hooks, with 1 after an error
      # (printed to stderr). A signal ends it with that signal.
      # @return [Integer] the child's pid
      def fork(&block)
        check_fork_safety!
        Process.fork { run_child(&block) }
      end

      # @param handler [#call] called in each job process as `handler.call(request, connection)`
      # @return [ForkServer]
      def start(handler:)
        check_fork_safety! # before the sockets exist, so a refusal leaves none open
        run_end, server_end = UNIXSocket.pair
        pid =
          fork do
            run_end.close
            Server.new(server_end, handler).run
          end
        new(pid, run_end)
      ensure
        server_end&.close
      end

      # Runs in a job process: forks `count` workers, each with its own pipe for
      # its output, and forwards their complete lines to `connection`. After a
      # worker's pipe closes, writes its exit as an `x` line, marked `partial`
      # when its output ended in the middle of a line.
      # @yieldparam index [Integer]
      # @yieldparam output [IO] the worker's pipe
      def run_workers(count, connection)
        workers = {}
        count.times do |index|
          reader, writer = IO.pipe
          begin
            pid =
              fork do
                # A worker keeps only its own pipe end, so a crash anywhere ends in EOF.
                [connection, reader, *workers.keys].each(&:close)
                writer.sync = true
                yield index, writer
              end
          ensure
            writer.close
          end
          workers[reader] = [index, pid]
        end
        forward(workers, connection)
      rescue Exception
        kill(workers.values.map(&:last))
        raise
      end

      # Stops and reaps children whose work is thrown away anyway.
      def kill(pids, signal = "KILL")
        pids.each do |pid|
          Process.kill(signal, pid)
          Process.wait(pid)
        rescue Errno::ESRCH, Errno::ECHILD
          nil
        end
      end

      def encode_error(error)
        JSON.generate(class: error.class.name, message: error.message)
      end

      # Rebuilds an error of the same class when the class exists here.
      def decode_error(json)
        data = JSON.parse(json)
        klass = Object.const_get(data["class"]) if Object.const_defined?(data["class"])
        return klass.allocate.exception(data["message"]) if klass.is_a?(Class) && klass <= Exception

        Error.new("#{data["class"]}: #{data["message"]}")
      end

      private

      def run_child
        trap("INT", "DEFAULT") # the server ignores Ctrl-C, its children don't
        trap("CHLD", "DEFAULT")
        status = 0
        begin
          yield
        rescue SignalException => e
          # Dies of the signal itself, so the parent reports it as one, and
          # without a backtrace on Ctrl-C.
          $stdout.flush
          trap(e.signo, "SYSTEM_DEFAULT")
          Process.kill(e.signo, Process.pid)
          sleep
        rescue SystemExit => e
          status = e.status
        rescue Exception => e
          $stderr.write(e.full_message)
          status = 1
        end
        $stdout.flush
        $stderr.flush
        Process.exit!(status)
      end

      def forward(workers, connection)
        buffers = Hash.new { |hash, reader| hash[reader] = String.new(encoding: Encoding::BINARY) }
        until workers.empty?
          ready, = IO.select([*workers.keys, connection])
          ready.each do |io|
            # The run sends nothing after the request, so this is the run going
            # away. The workers are killed on the way out.
            exit(1) if io == connection

            chunk = io.read_nonblock(65_536, exception: false)
            next if chunk == :wait_readable

            if chunk.nil?
              index, pid = workers.delete(io)
              io.close
              _, status = Process.wait2(pid)
              partial = "partial " unless buffers.delete(io).to_s.empty?
              connection.write(frame("x", index, "#{partial}#{describe(status)}"))
            else
              buffer = buffers[io] << chunk
              newline = buffer.rindex("\n")
              connection.write(buffer.slice!(0..newline)) if newline
            end
          end
        end
      end
    end

    def initialize(pid, control)
      @pid = pid
      @control = control
    end

    # Starts a job in a new process.
    # @param request [Hash] sent with Marshal, so the values keep their types
    #   (e.g. a step's chunk boundaries: dates, binary keys). It's one message
    #   per job between our own processes; everything a job sends back is text.
    # @return [Job]
    # @raise [Error] when the server is gone
    def start_job(request)
      run_end, job_end = UNIXSocket.pair
      @control.send_io(job_end)
      # Only the job and the server may hold the other end, or writing a large
      # request to a job that never reads it would block forever.
      job_end.close
      begin
        run_end.write(Marshal.dump(request))
      rescue Errno::EPIPE, Errno::ECONNRESET
        # The job ended without reading it; its output and status say why.
      end
      Job.new(run_end)
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError
      run_end.close
      raise Error, "The fork server is gone"
    ensure
      job_end&.close
    end

    # Stops the server, which stops the jobs that still run and their workers.
    def stop
      @control.close
      Process.wait(@pid)
    rescue Errno::ECHILD
      nil
    end

    # The run's side of a job.
    class Job
      WorkerExit = Data.define(:index, :status, :partial)

      # @return [Exception, nil] what the job reported when it failed
      attr_reader :error

      def initialize(connection)
        @connection = connection
      end

      # Yields a {Message} for each line the job or a worker sent, and a
      # {WorkerExit} for each worker exit.
      # @raise [Error] when the output ends in the middle of a line
      def each
        while (line = @connection.gets)
          raise Error, "The job's output ended in the middle of a line" unless line.end_with?("\n")

          message = ForkServer.parse(line)
          case message.tag
          when "x"
            status = message.payload.delete_prefix("partial ")
            yield WorkerExit.new(index: message.index, status:, partial: status != message.payload)
          when "e"
            @error = ForkServer.decode_error(message.payload)
          when "s"
            @status = message.payload
          else
            yield message
          end
        end
      rescue Errno::ECONNRESET
        # The job ended without reading its whole request; its status came first.
        nil
      end

      # @return [String] how the job process exited (see {.describe}), once {#each} is done
      def status
        @status or raise Error, "The fork server is gone, so the job's exit status is unknown"
      end

      def close
        @connection.close
      end
    end

    # Runs in the server process.
    class Server
      def initialize(control, handler)
        @control = control
        @handler = handler
        @jobs = {} # pid => connection
      end

      def run
        trap("INT", "IGNORE") # Ctrl-C ends the workers; the server stays to report it
        @wakeup, @waker = IO.pipe
        trap("CHLD") { @waker.write_nonblock(".", exception: false) }
        # Compacts the heap, so the jobs and workers share its pages copy-on-write.
        Process.warmup

        loop do
          ready, = IO.select([@control, @wakeup])
          reap if ready.include?(@wakeup)
          next unless ready.include?(@control)

          _, _, _, rights = @control.recvmsg(1, 0, nil, scm_rights: true)
          break unless rights # the run is done or gone
          start_job(rights.unix_rights.first)
        end
      ensure
        # TERM, so a job still gets to stop its workers.
        ForkServer.kill(@jobs.keys, "TERM")
      end

      private

      def start_job(connection)
        pid =
          ForkServer.fork do
            # A job keeps only its own connection.
            [@control, @wakeup, @waker, *@jobs.values].each(&:close)
            run_job(connection)
          end
        @jobs[pid] = connection
      rescue StandardError => e
        connection.write(ForkServer.frame("e", 0, ForkServer.encode_error(e)))
        finish(connection, nil)
      end

      def run_job(connection)
        request = read_request(connection)
        @handler.call(request, connection) if request
      rescue StandardError => e
        # Sent so the run fails with the same error; raised so it's shown like a worker's.
        connection.write(ForkServer.frame("e", 0, ForkServer.encode_error(e)))
        raise
      end

      def read_request(connection)
        Marshal.load(connection) # rubocop:disable Security/MarshalLoad -- written by the run, our parent's parent
      rescue EOFError
        nil # the run went away before it sent it
      end

      def reap
        @wakeup.read_nonblock(4096, exception: false)
        while (pid, status = Process.wait2(-1, Process::WNOHANG))
          finish(@jobs.delete(pid), status)
        end
      rescue Errno::ECHILD
        nil
      end

      # The job's status is the last line on its connection.
      def finish(connection, status)
        connection.write(ForkServer.frame("s", 0, ForkServer.describe(status)))
      rescue Errno::EPIPE, Errno::ECONNRESET
        nil # the run gave up on the job
      ensure
        connection.close
      end
    end
    private_constant :Server
  end
end
