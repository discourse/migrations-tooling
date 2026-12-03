# frozen_string_literal: true

module Migrations
  module Database
    # Streams the rows of a query in single-row mode. The connection can't run
    # another query until every row is read or the stream is closed. Iterating
    # with a block closes it at the end, also when the block raises or breaks.
    # Closing early cancels the query, so the rest isn't sent at all.
    class PostgresStream
      include Enumerable

      # Raised when a stream is read a second time.
      class ConsumedError < StandardError
      end

      # @return [Integer] the number of columns in the result
      attr_reader :column_count

      # @param connection [PG::Connection]
      # @param sql [String] a query with `$1`, `$2`, … placeholders
      # @param params [Array] the values for the placeholders
      # @param arrays [Boolean] yield rows as arrays instead of hashes; a single
      #   column is yielded as its value
      # @raise [PG::Error] if the query fails before the first row
      def initialize(connection, sql, params = [], arrays: false)
        @connection = connection
        @arrays = arrays
        @connection.send_query_params(sql, params)

        begin
          @connection.set_single_row_mode
          @result = @connection.get_result
          @result&.check
          @column_count = @result ? @result.nfields : 0
        rescue Exception
          begin
            close
          rescue StandardError
            # The query's own error is the one worth reporting.
          end
          raise
        end
      end

      # @return [self]
      # @raise [ConsumedError] if the stream was read or closed before
      def each(&block)
        return enum_for(:each) unless block
        raise ConsumedError, "A database stream can only be read once" if @closed

        begin
          while @result
            if @arrays && @column_count == 1
              @result.stream_each_row { |row| yield row[0] }
            elsif @arrays
              @result.stream_each_row(&block)
            else
              @result.stream_each(&block)
            end
            @result.clear
            @result = @connection.get_result
          end
        ensure
          close
        end

        self
      end

      # @return [void]
      def close
        return if @closed
        @closed = true

        if @result
          # Stopped early. Reading the remaining rows can take as long as the
          # whole query, so ask the server to stop sending them.
          @connection.cancel
          @result.clear
          @result = nil
        end

        while (pending = @connection.get_result)
          pending.clear
        end
      end
    end
  end
end
