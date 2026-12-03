# frozen_string_literal: true

module Migrations
  module Conversion
    # The worker's end of the progress channel. Writes one line per call down the
    # pipe to the step's job, which forwards it to the coordinator. The lines are
    # the fork server's ({ForkServer.frame}); this class owns what is in them,
    # in both directions, so the two can't drift apart: `p` is a progress batch,
    # `r` the worker's one result.
    # The result line can't be split by its own data: JSON forbids raw control
    # characters in strings, so `JSON.generate` escapes any newline in the result
    # as `\n` and it stays one physical line.
    class PipeProgressChannel
      # @param io [IO] the worker's pipe, or the job's connection when the job
      #   runs the worker itself
      def initialize(io, index: 0)
        @io = io
        @index = index
      end

      def report_progress(progress:, warnings:, errors:)
        @io.write(ForkServer.frame("p", @index, "#{progress} #{warnings} #{errors}"))
      end

      def report_result(result)
        @io.write(ForkServer.frame("r", @index, JSON.generate(result)))
      end

      # @param message [ForkServer::Message]
      # @return [Array, nil] `[:progress, increment, warnings, errors]`,
      #   `[:result, object]`, or nil for a tag that isn't the channel's
      def self.decode(message)
        case message.tag
        when "p"
          [:progress, *message.payload.split.map(&:to_i)]
        when "r"
          [:result, JSON.parse(message.payload)]
        end
      end
    end
  end
end
