# frozen_string_literal: true

module Migrations
  module Conversion
    # The worker's end of the progress channel. Writes one line per call down the
    # pipe to the step's job, which forwards it to the coordinator, which reads it
    # back through {.parse} — both directions of the line format live here, so
    # they can't drift apart.
    # The leading tag tells the two message kinds apart: `p` for a progress batch,
    # `r` for the worker's one result; the worker's index follows. The result
    # line can't be split by its own data: JSON forbids raw control characters in
    # strings, so `JSON.generate` escapes any newline in the result as `\n` — one
    # physical line, whatever the result contains, so it survives `gets`.
    class PipeProgressChannel
      # @param io [IO] the worker's pipe, or the job's connection when the job
      #   runs the worker itself
      def initialize(io, index: 0)
        @io = io
        @index = index
      end

      def report_progress(progress:, warnings:, errors:)
        @io.write("p #{@index} #{progress} #{warnings} #{errors}\n")
      end

      def report_result(result)
        @io.write("r #{@index} #{JSON.generate(result)}\n")
      end

      # Parses one line the worker wrote. Returns `[:progress, index, increment,
      # warnings, errors]`, `[:result, index, object]`, or nil for an unknown tag.
      def self.parse(line)
        tag, index, payload = line.split(" ", 3)

        case tag
        when "p"
          increment, warnings, errors = payload.split
          [:progress, index.to_i, increment.to_i, warnings.to_i, errors.to_i]
        when "r"
          [:result, index.to_i, JSON.parse(payload)]
        end
      end
    end
  end
end
