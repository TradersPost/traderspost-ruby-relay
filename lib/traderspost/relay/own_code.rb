require 'securerandom'
require_relative 'log'
require_relative 'refused'
require_relative 'sessions'
require_relative 'stop'

module TradersPost
  module Relay
    # Your own code runs for a person while it is wanted, and in one process at a time.
    # @api private
    class OwnCode
      # What it may be behind.
      BEHIND = 8192

      def initialize(member)
        @member = member
        @people = member.people
        @lock = Mutex.new
        @working = false
        @bell = Bell.new
      end

      def running?
        !@stop.nil?
      end

      # Sees to it that it runs somewhere.
      def need
        return unless @people.start && @people.happened

        @lock.synchronize do
          return if @working
          # With always_on this is asked again each minute. Another process may have room.
          unless @people.room.for_people?
            return @people.log.warn('There is no room here to run your own code for one more person.')
          end

          @people.work { work }
          @working = true
        end
      rescue ThreadError => e # there are too many already
        @people.log.error("Your own code did not start: #{e.message}")
      end

      # Looks at once whether it is still wanted.
      def look
        @bell.ring
      end

      # It has a queue of its own, so slow code holds up no device.
      def hear(event)
        heard = @heard or return
        return heard.push(event) if heard.size < BEHIND

        @people.log.error("Your own code is too slow: a #{event.class.name} was dropped")
      rescue ClosedQueueError
        nil # it has just stopped
      end

      private

      # Goes on for as long as it is wanted. This process needs the claim. The others ask for the claim too, and get it
      # when this one gives it back or dies.
      def work
        @holder = SecureRandom.hex(16)
        loop do
          if @member.wanted?
            mine = claim
            start if mine && !running?
            finish if !mine && running?
            @bell.wait(@people.times.claim_every)
          elsif running?
            finish
          elsif over?
            return
          end
        end
      end

      # Somebody can have come since it was last asked.
      def over?
        @lock.synchronize { @working = @member.wanted? }
        !@working
      end

      def claim
        asked = @people.times.steady
        mine = ask_for_claim
        @claimed = asked if mine

        mine
      rescue StoreFailed => e
        @people.log.warn("The store did not say who runs your own code: #{e.reason}")
        # Nobody else gets the claim before it is over. It stops while there is time to ask once more.
        times = @people.times
        running? && times.steady - @claimed < times.claim_lasts - times.claim_every - Times::STORE
      end

      def ask_for_claim
        @people.vault.claim(claim_at, @holder, @people.times.claim_lasts)
      end

      def claim_at
        "own/#{Sessions.key(@member.key)}"
      end

      def start
        stop = Stop.new
        heard = Thread::Queue.new
        @heard = heard
        @stop = stop
        @running = Thread.new do
          guard { @people.start.call(@member.person) }
          while !stop.requested? && (event = heard.pop)
            guard { @people.happened.call(@member.person, event, stop) }
          end
        end
      rescue ThreadError => e # there are too many already
        @stop = @heard = nil
        @people.log.error("Your own code did not start, and is tried again: #{e.message}")
      end

      # The claim stays until your own code has stopped. Otherwise two processes could do the same.
      def finish
        @stop.request
        @heard.close.clear
        still_mine until @running.join(@people.times.claim_every)
        @stop = @heard = @running = nil
        @member.own_code_ended
        @people.vault.give_back(claim_at, @holder)
      end

      def still_mine
        why = 'it has the claim' unless ask_for_claim
      rescue StoreFailed => e
        why = e.reason
      ensure
        @people.log.error("Your own code is slow to stop, and may run in another process by now: #{why}") if why
      end

      # Keeps the server up when your own code fails.
      def guard
        yield
      rescue StandardError, ScriptError, SystemStackError => e
        @people.log.error("Your own code failed: #{Log.tell(e)}")
      end
    end
  end
end
