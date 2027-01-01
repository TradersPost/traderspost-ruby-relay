require_relative 'refused'
require_relative 'times'
require_relative 'tokens'

module TradersPost
  module Relay
    # A device that is signed in, as this process knows it. The store has the truth.
    # @api private
    class Session
      attr_reader :key, :ends, :scopes
      # When this process last saw it in the store.
      attr_accessor :checked

      def initialize(key, saved, oauth, vault, times, log)
        @key = key
        @ends = saved[:ends]
        @scopes = saved[:scopes]
        @tokens = Tokens.new(**saved[:tokens])
        @oauth = oauth
        @vault = vault
        @times = times
        @log = log
        @checked = times.steady
        @lock = Mutex.new # for the tokens and the renewal
        @joining = Mutex.new # held while the person is looked up
      end

      # The keys in the store.
      def at
        "session/#{key}"
      end

      def person_at
        "person/#{key}"
      end

      def over?
        ends <= @times.now
      end

      # The token for TradersPost, renewed when it is about to end. Who asks meanwhile waits for the same renewal. That
      # has a thread of its own, so it goes on when the one who asked is stopped.
      def access_token
        renewal = @lock.synchronize do
          return @tokens.access unless @tokens.expired?(@times.now)

          @renewal = Thread.new { renew } unless @renewal&.alive?
          @renewal
        end

        renewal.value
      end

      # Ends it at TradersPost, with the tokens in the store, as another process may have renewed them. The block ends
      # it here.
      def revoke
        @vault.alone("renew/#{key}", Times::RENEWAL) do
          saved = @vault.load(at)
          yield
          tokens = Tokens.new(**saved[:tokens]) if saved
          @oauth.revoke(tokens.refresh || tokens.access) if tokens
        end
      end

      # Who it is. The block looks that up, once. A sign-in that is over joins nobody.
      def join
        @joining.synchronize do
          raise SignInEnded if @left

          @member ||= yield
        end
      end

      # It joins nobody from now on.
      # @return the one it had joined, or nil
      def leave
        @joining.synchronize do
          @left = true
          member = @member
          @member = nil
          member
        end
      end

      def inspect
        '#<Session>'
      end

      private

      # After a renewal the access token from before works until its own end, so another process can go on with it.
      def renew
        Thread.current.report_on_exception = false
        @vault.alone("renew/#{key}", Times::RENEWAL) do
          saved = @vault.load(at)
          tokens = Tokens.new(**saved[:tokens]) if saved
          raise SignInEnded if tokens.nil? || (tokens.refresh.nil? && tokens.expired?(@times.now))

          # When it is not about to end, another process renewed it.
          tokens = refresh(saved, tokens) if tokens.expired?(@times.now)
          @lock.synchronize { @tokens = tokens }
          tokens.access
        end
      end

      def refresh(saved, tokens)
        tokens = Tokens.of(@oauth.refresh(refresh_token: tokens.refresh))
        save(saved.merge(tokens: tokens.to_h))

        tokens
      rescue OAuthError => e
        raise not_now(e) unless e.status.between?(400, 499) && e.status != 429

        @vault.forget(at)
        raise SignInEnded
      rescue TradersPost::Error => e
        raise not_now(e)
      end

      # It is tried again at the next call. When TradersPost did renew it and only the answer was lost, that ends the
      # sign-in, which nobody could have used any more. When it did not, such as while it was down, nobody is signed
      # out.
      def not_now(error)
        @log.warn("A token was not renewed, and is tried again: #{error.message}")

        NotReady.new
      end

      # Without it the sign-in ends with this process, so it tries more than once.
      def save(saved)
        tries ||= 0
        @vault.save(at, saved, ends)
      rescue StoreFailed => e
        if (tries += 1) < 3
          sleep(0.5)
          retry
        end
        @log.error("New tokens were not saved, so somebody has to sign in again later: #{e.reason}")
      end
    end
  end
end
