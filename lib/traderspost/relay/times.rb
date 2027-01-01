module TradersPost
  module Relay
    # How long things last, in seconds. Shorter in the tests, which can also put the clock ahead.
    # @api private
    class Times
      SIGN_IN = 600
      SESSION = 30 * 24 * 3600
      # TradersPost deletes an app that nobody signed in to for 30 days.
      REGISTERED = 29 * 24 * 3600
      # A token that ends this soon is renewed first.
      RENEW_BEFORE = 60
      # A call to TradersPost.
      CALL = 30
      # A question to the store.
      STORE = 10
      # A renewal is one call, a look in the store and a few tries to save, and no other process renews meanwhile.
      RENEWAL = CALL + (4 * STORE)

      # How long a connection to TradersPost stays when the last device left. A page that is loaded again, or a short
      # loss, then costs nothing.
      attr_reader :linger
      # A process that dies without a word keeps its people this long. Then another process goes on.
      attr_reader :claim_lasts, :claim_every
      # How long a process goes on with a sign-in that ended in another one.
      attr_reader :check_every
      attr_accessor :ahead

      def initialize(linger: 30, claim_lasts: 60, claim_every: 15, check_every: 60)
        @linger = linger
        @claim_lasts = claim_lasts
        @claim_every = claim_every
        @check_every = check_every
        @ahead = 0
      end

      # The time of day, for what other processes see too.
      def now
        Time.now.to_f + ahead
      end

      # Only to measure how long something took: nobody sets this clock.
      def steady
        Process.clock_gettime(Process::CLOCK_MONOTONIC) + ahead
      end
    end
  end
end
