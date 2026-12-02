# frozen_string_literal: true

require "pg"

module Migrations
  module Database
    module Drivers
      # PostgreSQL connections stay open while workers are forked.
      class Postgres
        # @param settings [Hash] the connection parameters for `PG::Connection.new`
        # @param quiet [Boolean] whether to suppress notices from the server
        def initialize(settings, quiet: false)
          @settings = settings
          @quiet = quiet
        end

        def fork_policy
          :detach
        end

        def open
          PG::Connection.new(@settings)
        end

        def configure(connection)
          connection.type_map_for_results = PG::BasicTypeMapForResults.new(connection)
          connection.field_name_type = :symbol
          connection.exec("SET client_min_messages TO WARNING") if @quiet
        end

        def close(connection)
          connection.finish unless connection.finished?
        end

        def detach(connection)
          return if connection.finished?

          begin
            socket = connection.socket_io
          rescue PG::ConnectionBad
            # libpq already dropped the socket of a broken session, so there is
            # nothing left that could reach the parent's session.
            return
          end

          # PQfinish writes Terminate. Redirect the socket first so it cannot close
          # the parent's session.
          socket.reopen(IO::NULL)
        end
      end
    end
  end
end
