module TradersPost
  module Relay
    # Keeps what this server must still know after it slept or started again, and shares it with the other processes of
    # the app. Without another one it is in the memory of this process, and is forgotten when the process ends.
    #
    # To keep it in the database that you have, write a class with these five methods. The values are encrypted before
    # they come, so it only has to keep bytes. It is called by many threads at the same time, each time by a new one. A
    # question that got no answer in 10 seconds counts as failed: let it give up by then too.
    class MemoryStore
      def initialize
        @lock = Mutex.new
        @values = {}
        @claims = {}
      end

      # The value of a key (a binary String), or nil when there is none or its time is over.
      def get(key)
        @lock.synchronize { @values[key]&.then { |value, ends| value if ends > Time.now } }
      end

      # Keeps a value until `ends` (a Time), in place of the one before.
      def put(key, value, ends)
        @lock.synchronize do
          @values.delete_if { |_, (_, over)| over <= Time.now }
          @values[key] = [value.dup.freeze, ends]
        end
      end

      # Takes a value away, and says whether there was one. Of two calls at the same time only one may hear that there
      # was.
      def delete(key)
        @lock.synchronize do
          _, ends = @values.delete(key)

          !ends.nil? && ends > Time.now
        end
      end

      # The keys that begin with `prefix`. Only a server that is always on asks.
      def keys(prefix)
        @lock.synchronize { @values.filter_map { |key, (_, ends)| key if key.start_with?(prefix) && ends > Time.now } }
      end

      # Gives a key to `holder` for so many seconds, and says whether it did. It does not when another holder has the
      # key and their time is not over. The one who has it may claim it again, for longer, and gives it back with 0
      # seconds. It must do this in one step, as an SQL "INSERT ... ON CONFLICT ... DO UPDATE ... WHERE" does. Claims
      # and values are apart: a key can have both.
      def claim(key, holder, seconds)
        @lock.synchronize do
          has, ends = @claims[key]
          next false if has && has != holder && ends > Time.now

          seconds.positive? ? @claims[key] = [holder, Time.now + seconds] : @claims.delete(key)
          true
        end
      end
    end
  end
end
