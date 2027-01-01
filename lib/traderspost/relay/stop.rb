module TradersPost
  module Relay
    # Says when your own code must stop for a person, as another process may go on with it.
    class Stop
      def initialize
        @lock = Mutex.new
        @changed = ConditionVariable.new
        @requested = false
      end

      def requested?
        @requested
      end

      # Waits like `sleep`, but not for longer than your own code may run. It says false when that is over.
      def sleep(seconds)
        till = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        @lock.synchronize do
          until @requested
            left = till - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            return true if left <= 0

            @changed.wait(@lock, left)
          end
        end

        false
      end

      # @api private
      def request
        @lock.synchronize do
          @requested = true
          @changed.broadcast
        end
      end
    end

    # Wakes the one who waits before the time is over.
    # @api private
    class Bell
      def initialize
        @lock = Mutex.new
        @rang = ConditionVariable.new
        @ringing = false
      end

      def ring
        @lock.synchronize do
          @ringing = true
          @rang.signal
        end
      end

      def wait(seconds)
        @lock.synchronize do
          @rang.wait(@lock, seconds) unless @ringing
          @ringing = false
        end
      end
    end
  end
end
