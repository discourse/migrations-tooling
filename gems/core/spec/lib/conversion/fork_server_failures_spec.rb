# frozen_string_literal: true

# How a step fails when one of its processes does, with real processes started
# by the fork server.
RSpec.describe Migrations::Conversion::StepScheduler, :integration do
  include_context "with a conversion run"

  after { remove_test_const("TempForkSteps") if Object.const_defined?("TempForkSteps") }

  # A step over 20 items. A partitioned one runs on several workers.
  def step_class(partitioned: false, &processor)
    Class.new(Migrations::Conversion::Step) do
      source do
        partition_by :id, from: "items" if partitioned

        def partition_boundaries(count)
          (0...count).map { |index| index * 20 / count }
        end

        def items
          all = Array.new(20) { |index| { id: index } }
          return all unless chunk

          lower, upper = chunk
          all.select do |item|
            (lower.nil? || item[:id] >= lower) && (upper.nil? || item[:id] < upper)
          end
        end
      end

      processor(&processor)
    end
  end

  def define_steps(steps)
    Object.const_set("TempForkSteps", Module.new)
    steps.each { |name, klass| TempForkSteps.const_set(name, klass) }
    steps.values
  end

  def run_steps(step_classes, budget: 4, **options)
    reporter = MiniProgress::Factory.build(titles: step_classes.map(&:title))
    run_scheduler(
      step_classes:,
      budget:,
      reporter:,
      step_factory: ->(step_class) { step_class.new },
      **options,
    )
  ensure
    reporter&.close
  end

  def insert_into(table)
    proc do
      define_method(:process) do |item|
        Migrations::Database::IntermediateDB.insert(
          "INSERT INTO #{table} (id) VALUES (?)",
          item[:id],
        )
      end
    end
  end

  def shard_files
    Dir[File.join(File.dirname(@db_path), "shards", "shard-*")]
  end

  it "names the signal that killed a worker, finishes the other steps and discards the shard" do
    steps =
      define_steps(
        Killed:
          step_class(partitioned: true) do
            def process(item)
              Process.kill("KILL", Process.pid) if item[:id] == 5
              Migrations::Database::IntermediateDB.insert(
                "INSERT INTO topics (id) VALUES (?)",
                item[:id],
              )
            end
          end,
        Healthy: step_class(&insert_into("users")),
      )

    expect { run_steps(steps) }.to raise_error(Migrations::Conversion::ConvertError, /SIGKILL/)

    Migrations::Database::IntermediateDB.close
    expect(rows("users")).to eq((0..19).to_a)
    expect(rows("topics")).to eq([])
    expect(shard_files).to be_empty
  end

  it "shows a worker's error on stderr and fails the step" do
    steps =
      define_steps(
        Raising:
          step_class do
            def setup
              raise "setup exploded"
            end
          end,
      )

    expect do
      expect { run_steps(steps) }.to raise_error(Migrations::Conversion::ConvertError)
    end.to output(/setup exploded/).to_stderr_from_any_process
  end

  it "fails the step with the class and message of a failed shared data load" do
    steps = define_steps(Shared: step_class(&insert_into("users")))
    shared_args = ->(_step_class) { raise KeyError, "no usernames" }

    expect { run_steps(steps, shared_args:) }.to raise_error(
      Migrations::Conversion::ConvertError,
      /KeyError: no usernames/,
    )
  end

  it "fails a step whose job dies after sending its result, without running the reducer" do
    reducer_calls = File.join(File.dirname(@db_path), "reducer-calls")
    steps =
      define_steps(
        Dying:
          step_class do
            def process(item)
            end

            def result
              [1]
            end

            # Runs after the result was sent.
            def cleanup
              Process.kill("KILL", Process.pid)
            end
          end,
      )
    steps
      .first
      .define_singleton_method(:combine_results) do |_results, _tracker|
        File.write(reducer_calls, "called")
      end

    expect { run_steps(steps) }.to raise_error(Migrations::Conversion::ConvertError, /SIGKILL/)
    expect(File.exist?(reducer_calls)).to be false
  end

  it "fails the last step when the fork server dies before it reports the job" do
    steps =
      define_steps(
        Last:
          step_class do
            # The job runs a single worker itself, so its parent is the server.
            def process(item)
              Process.kill("KILL", Process.ppid) if item[:id] == 0
            end
          end,
      )

    expect { run_steps(steps) }.to raise_error(
      Migrations::Conversion::ConvertError,
      /fork server is gone/,
    )
  end

  it "fails the step when a worker's output ends in the middle of a line" do
    steps =
      define_steps(
        Cut:
          step_class(partitioned: true) do
            def process(item)
            end

            def cleanup
              channel = ObjectSpace.each_object(Migrations::Conversion::PipeProgressChannel).first
              channel.instance_variable_get(:@io).write("r 0 [1,")
              Process.exit!(0)
            end
          end,
      )

    expect { run_steps(steps) }.to raise_error(
      Migrations::Conversion::ConvertError,
      /ended in the middle of a line/,
    )
  end

  it "succeeds when no worker sends a result" do
    steps = define_steps(Quiet: step_class(partitioned: true, &insert_into("topics")))
    steps
      .first
      .define_singleton_method(:combine_results) { |results, _tracker| raise unless results.empty? }

    run_steps(steps)

    Migrations::Database::IntermediateDB.close
    expect(rows("topics")).to eq((0..19).to_a)
  end

  it "fails a step the fork server doesn't know" do
    early = define_steps(Early: step_class(&insert_into("users")))
    Migrations::Database::IntermediateDB.close
    step_job = Migrations::Conversion::StepJob.new(step_factory: ->(step_class) { step_class.new })
    server = Migrations::ForkServer.start(handler: step_job)
    TempForkSteps.const_set("Late", step_class(&insert_into("topics")))
    step_classes = [*early, TempForkSteps::Late]
    reporter = MiniProgress::Factory.build(titles: step_classes.map(&:title))
    @writer = Migrations::Database::Connection.new(path: @db_path)
    Migrations::Database::IntermediateDB.setup(@writer)

    expect do
      with_deadline(30) do
        described_class.new(
          step_classes:,
          budget: 2,
          reporter:,
          step_job:,
          shard_manager: @shard_manager,
          writer: @writer,
          fork_server: server,
        ).run
      end
    end.to raise_error(
      Migrations::Conversion::ConvertError,
      /doesn't know the step TempForkSteps::Late/,
    )
  ensure
    reporter&.close
    server&.stop
  end

  it "hands the workers their chunk boundaries with the types the source returned" do
    keyed_by =
      lambda do |boundaries|
        Class.new(Migrations::Conversion::Step) do
          source do
            partition_by :id, from: "items"
            define_method(:partition_boundaries) { |_count| boundaries }
            define_method(:items) do
              unless chunk.compact.all? { |value| boundaries.include?(value) }
                raise "chunk #{chunk.inspect}"
              end
              []
            end
          end

          processor do
            def process(item)
            end
          end
        end
      end
    dates = [Date.new(2024, 1, 1), Date.new(2024, 6, 1), Date.new(2025, 1, 1)]
    binary_ids = ["\x00\xFF\x10".b, "\x80\x00\x01".b, "\xFE\xFF\xFF".b]

    run_steps(define_steps(Dated: keyed_by.call(dates), Binary: keyed_by.call(binary_ids)))
  end

  it "gives a worker none of another step's descriptors", if: File.directory?("/proc/self/fd") do
    descriptors_dir = File.join(File.dirname(@db_path), "descriptors")
    FileUtils.mkdir_p(descriptors_dir)
    steps =
      define_steps(
        Listing:
          step_class(partitioned: true) do
            # Every worker runs this once, however many chunks it gets.
            def setup
              path = File.join(ENV.fetch("FORK_SPEC_DESCRIPTORS"), Process.pid.to_s)
              File.write(path, descriptor_targets.join("\n"))
            end

            def process(item)
            end
          end,
        # Runs at the same time, holding its own connection and pipes.
        Busy:
          step_class do
            def process(item)
              sleep 0.01
            end
          end,
      )

    ENV["FORK_SPEC_DESCRIPTORS"] = descriptors_dir
    # What the spec process itself was started with (CI hands it extra pipes).
    inherited = descriptor_targets
    run_steps(steps, budget: 4)

    listings =
      Dir.children(descriptors_dir).map { |name| File.read(File.join(descriptors_dir, name)).lines }
    expect(listings.size).to eq(3)
    listings.each do |targets|
      # Its own output pipe and the step's chunk queue; no socket at all.
      expect(targets.grep(/\Asocket:/)).to be_empty
      own = targets.map(&:chomp) - inherited
      expect(own.grep(/\Apipe:/).size).to eq(2),
      "worker has #{own.inspect}, the spec had #{inherited.inspect}"
    end
  ensure
    ENV.delete("FORK_SPEC_DESCRIPTORS")
  end
end
