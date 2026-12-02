# frozen_string_literal: true

module Migrations
  module Database
    # Keeps a database connection in a valid state when workers are forked.
    class ManagedConnection
      # Raised when the connection is not open.
      class UnavailableError < StandardError
      end

      # Raised when the connection is already in use.
      class BusyError < StandardError
      end

      # Raised when a worker uses an inherited connection.
      class DiscardedError < UnavailableError
      end

      # Opening cannot overlap with a fork. The connection may exist before the
      # constructor returns it to Ruby.
      # @param driver [Object] opens and configures the database connection
      # @param discarded_message [String, nil] what a worker that uses the
      #   inherited connection should do instead
      # @yieldparam connection [ManagedConnection] closed when the block returns
      # @return [ManagedConnection] the open connection, or the block's result
      def self.open(driver, discarded_message: nil)
        connection = Lifecycle.synchronize { new(driver, discarded_message:) }
        return connection unless block_given?

        begin
          yield connection
        ensure
          connection.close
        end
      end

      def initialize(driver, discarded_message: nil)
        @driver = driver
        @discarded_message = discarded_message
        @policy = driver.respond_to?(:fork_policy) ? driver.fork_policy : :forbid_fork
        @shared = driver.respond_to?(:shared_operations?) && driver.shared_operations?
        unless %i[forbid_fork detach reopen].include?(@policy)
          raise ArgumentError, "Unknown fork policy: #{@policy.inspect}"
        end

        @pid = Process.pid
        @mutex = Mutex.new
        @operation_depth = 0
        @state = :closed

        Lifecycle.register(self)
        begin
          open!
        rescue Exception => error
          begin
            close!
          rescue Exception => close_error
            # The handle may still be open, so it stays registered and keeps
            # blocking unsafe forks.
            fail!(close_error)
          end
          raise error
        end
      end
      private_class_method :new

      # @yieldparam connection [Object] the driver's database connection
      # @return the block's result
      # @raise [BusyError] if another thread, fiber or stream is using a connection
      #   that cannot share operations
      # @raise [UnavailableError] if the connection is not open
      # @raise [Lifecycle::UnsafeForkError] with `:reopen`, when called inside
      #   a fork batch on the forking thread
      def with(&block)
        if reopen_after_fork?
          Lifecycle.synchronize { with_connection(&block) }
        else
          with_connection(&block)
        end
      end

      # @return [void]
      # @raise [BusyError] if an operation or stream is still running
      def close
        return if @state == :discarded

        Lifecycle.synchronize { close! }
      end

      # @return [Boolean] true unless the connection is open in the current process
      def closed?
        @state != :open || @pid != Process.pid
      end

      # @return [void]
      # @raise [Lifecycle::UnsafeForkError] if the connection cannot be forked
      def check_before_fork!
        unless @state == :open
          raise Lifecycle::UnsafeForkError, "#{@driver.class} #{state_description}"
        end

        if @operation_depth > 0 && @operation_owner == current_owner
          raise Lifecycle::UnsafeForkError, "Cannot fork inside an active database operation"
        end

        if @policy == :forbid_fork
          raise Lifecycle::UnsafeForkError,
                "#{@driver.class} does not allow forks while open; close it before forking"
        end

        @driver.check_before_fork!(@connection) if reopen_after_fork?
      end

      # @return [void]
      def prepare_fork!
        return unless reopen_after_fork?

        begin
          @driver.close(@connection)
          @connection = nil
          @state = :suspended
        rescue Exception => error
          fail!(error)
          raise
        end
      end

      # @return [void]
      def restore_after_fork!
        return unless @state == :suspended

        begin
          open!
        rescue Exception => error
          begin
            @driver.close(@connection) if @connection
            @connection = nil
          ensure
            fail!(error)
          end
          raise
        end
      end

      # @return [void]
      def discard_after_fork!
        @driver.detach(@connection) if @connection
        @connection = nil
        @state = :discarded
        @mutex = Mutex.new
        @operation_depth = 0
      end

      # @param owner [Object] the thread, fiber or stream running the operation;
      #   the same owner may nest operations
      # @return [Object] the driver's database connection
      # @raise [UnavailableError] if the connection is not open
      # @raise [BusyError] if a different owner has an operation running and the
      #   connection cannot share operations
      # @raise [DiscardedError] in a worker that inherited the connection
      def start_operation(owner)
        @mutex.synchronize do
          check_owner!
          raise UnavailableError, "Database #{state_description}" unless @state == :open

          if !@shared && @operation_depth > 0 && @operation_owner != owner
            raise BusyError, "Database connection already has an active operation"
          end

          @operation_owner = owner
          @operation_depth += 1
          @connection
        end
      end

      # @return [void]
      def finish_operation
        @mutex.synchronize { @operation_depth -= 1 }
      end

      private

      def reopen_after_fork?
        @policy == :reopen
      end

      def fail!(error)
        @state = :failed
        @failure = error
      end

      def state_description
        description = "connection is #{@state}"
        description += " (#{@failure.class}: #{@failure.message})" if @state == :failed
        description
      end

      def current_owner
        reopen_after_fork? ? Thread.current : Fiber.current
      end

      def open!
        @connection = @driver.open
        @driver.configure(@connection)
        @state = :open
      end

      def close!
        @mutex.synchronize do
          check_owner!
          if @operation_depth > 0
            raise BusyError, "Cannot close a connection with an active operation"
          end

          @driver.close(@connection) if @connection
          @connection = nil
          @state = :closed
          Lifecycle.unregister(self)
        end
      end

      def with_connection
        connection = start_operation(current_owner)

        begin
          yield connection
        ensure
          finish_operation
        end
      end

      def check_owner!
        if @pid != Process.pid || @state == :discarded
          raise DiscardedError,
                @discarded_message ||
                  "Database connection belongs to another process; open a new connection in the worker"
        end
      end
    end
  end
end
