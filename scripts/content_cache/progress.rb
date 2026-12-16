# frozen_string_literal: true

module BulkImport
  class ContentCache
    class Progress
      def self.report(output)
        return yield nil unless output

        if Gem.loaded_specs.key?("mini_progress")
          require "mini_progress"
          reporter = MiniProgress::Factory.build(output:)
          yield reporter
        else
          yield new(output)
        end
      ensure
        reporter&.close
      end

      # The 2026.11 production bundle doesn't include MiniProgress.
      def initialize(output)
        @output = output
        @terminal = output.respond_to?(:tty?) && output.tty? && ENV["TERM"] != "dumb"
      end

      def start_step(title)
        @title = title
        @output.puts(title)
        self
      end

      def notice(message)
        @output.puts("    #{message}")
      end

      def begin_progress(max_progress:)
        @total = max_progress
        @current = 0
        @last_percent = 0
        @last_update = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        self
      end

      def update(increment_by:)
        @current += increment_by
        return if @total.zero?

        percent = @current * 100 / @total
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if @terminal
          return if percent < 100 && now - @last_update < 0.2
        else
          return if percent / 10 == @last_percent / 10 && now - @last_update < 10
        end
        @last_update = now
        @last_percent = percent
        line = "#{@title} #{percent}% (#{@current}/#{@total})"
        if @terminal
          @output.print("\r[#{("#" * (percent / 5)).ljust(20)}] #{line}")
        else
          @output.puts("    #{line}")
        end
      end

      def finish
        @output.puts if @terminal
        @output.puts("    #{@title} stopped") if $!
      end
    end
  end
end
