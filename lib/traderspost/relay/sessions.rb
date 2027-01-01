require 'digest'
require_relative 'refused'
require_relative 'session'

module TradersPost
  module Relay
    # The sign-ins. They are in the store, and those that this process used are here too.
    # @api private
    class Sessions
      def self.key(token)
        Digest::SHA256.hexdigest(token.to_s)
      end

      # The block is called with a sign-in that is over, after it was taken away here.
      def initialize(api, vault, times, log, &dropped)
        @api = api
        @vault = vault
        @times = times
        @log = log
        @dropped = dropped
        @lock = Mutex.new # never held during a call
        @known = {}
      end

      # The one who sent the request.
      def of(request)
        scheme, _, token = request.get_header('HTTP_AUTHORIZATION').to_s.partition(' ')
        session = find(Sessions.key(token)) if scheme.casecmp?('bearer') && !token.empty?

        session || raise(Refused.new(401, 'unauthorized', 'Sign in first.'))
      end

      # By its key, or nil when there is none. What this process knows is compared with the store once a minute, or
      # `now`.
      def find(key, now: false)
        session = @lock.synchronize { @known[key] }
        return drop(session) if session&.over?
        return session if session && !now && @times.steady - session.checked < @times.check_every

        saved = look(key, session)
        return session if saved == :unknown
        return remember(key, saved) if saved

        drop(session) if session
      end

      # Keeps a new one.
      def add(token, saved)
        key = Sessions.key(token)
        @vault.save("session/#{key}", saved, saved[:ends])

        remember(key, saved)
      end

      # Ends one, here and in the store. The other processes find out within a minute.
      def forget(session)
        @vault.forget(session.at)
        @vault.forget(session.person_at)
        drop(session)
      end

      # Ends one in this process.
      # @return [nil]
      def drop(session)
        @lock.synchronize { @known.delete(session.key) if @known[session.key].equal?(session) }
        @dropped.call(session)
        nil
      end

      def known
        @lock.synchronize { @known.values }
      end

      private

      def look(key, session)
        @vault.load("session/#{key}")
      rescue StoreFailed => e
        raise unless session

        @log.warn("The store did not say whether a sign-in still counts, so it does: #{e.reason}")
        :unknown
      end

      # There is one of each in this process. Two would renew the same token.
      def remember(key, saved)
        session, old = @lock.synchronize do
          @known[key] ||= Session.new(key, saved, @api.oauth(Api::App.new(**saved[:app])), @vault, @times, @log)
          @known[key].checked = @times.steady
          [@known[key], @known.values.select(&:over?)]
        end
        old.each { |one| drop(one) }

        session
      end
    end
  end
end
