require_relative 'member'
require_relative 'room'
require_relative 'sessions'
require_relative 'sockets'

module TradersPost
  module Relay
    # Who is there: everybody who used this process while they were signed in.
    # @api private
    class People
      attr_reader :api, :vault, :times, :log, :sessions, :sockets, :room, :start, :happened, :always_on

      def initialize(api, vault, times, log, always_on:, start:, happened:)
        @api = api
        @vault = vault
        @times = times
        @log = log
        @always_on = always_on
        @start = start
        @happened = happened
        @sessions = Sessions.new(api, vault, times, log) { |session| left(session) }
        @sockets = Sockets.new(log)
        @room = Room.new
        @lock = Mutex.new
        @members = {}
        @working = []
        @work_lock = Mutex.new # for the one above
        @stop = Stop.new
        watch if always_on
      end

      # Finds the person of a sign-in, or makes them. Two sign-ins share only when they are for the same account and
      # with the same permissions.
      def joined(session)
        session.join do
          account = account_of(session)
          key = "#{account[:id]} #{session.scopes.sort.join(' ')}"
          @lock.synchronize do
            raise NotReady if @stop.requested?

            (@members[key] ||= Member.new(self, key, account)).tap { |member| member.add(session) }
          end
        end
      end

      # Ends the live data of a sign-in. The other devices of the person go on, and nothing is left when there are none.
      def left(session)
        member = session.leave or return

        over = @lock.synchronize { member.remove(session) && @members.delete(member.key) }
        member.disconnect(session)
        member.stop if over
      end

      # Starts what must end before the process does.
      def work(&todo)
        @work_lock.synchronize do
          @working.select!(&:alive?)
          @working << Thread.new(&todo)
        end
      end

      # Looks once a minute who is still signed in, as they may have signed out in another process. When it is always
      # on, it also finds who signed in there, at the start too. Otherwise it begins with the first device.
      def watch
        @lock.synchronize do
          @watch ||= Thread.new do
            look if always_on
            look while @stop.sleep(times.check_every)
          end
        end
      end

      # Returns when the devices are disconnected, and your own code has stopped for everybody.
      def stop
        @stop.request
        @lock.synchronize { @members.values }.each(&:stop)
        sockets.stop
        @work_lock.synchronize { @working.dup }.each(&:join)
      end

      def stopped?
        @stop.requested?
      end

      private

      # Asked once for a sign-in, and then in the store.
      def account_of(session)
        known = vault.load(session.person_at)
        return known if known

        account = api.client { session.access_token }.account.get
        { id: account.id, name: account.name }.tap { |one| vault.save(session.person_at, one, session.ends) }
      end

      def look
        always_on ? look_at_all : with_devices.each { |session| sessions.find(session.key) }
      rescue StoreFailed => e
        log.warn("The store did not say who is signed in: #{e.reason}")
      rescue StandardError => e
        log.error("The look at who is signed in failed: #{Log.describe(e)}")
      end

      def look_at_all
        # Those that are known before the store is asked: one that comes meanwhile is not gone.
        known = sessions.known
        keys = vault.keys('session/').map { |key| key.delete_prefix('session/') }
        keys.each do |key|
          return nil if stopped?

          run_for(sessions.find(key))
        end
        known.each { |session| sessions.drop(session) unless keys.include?(session.key) }
      end

      def run_for(session)
        joined(session) if session
      rescue AuthenticationError, SignInEnded
        sessions.forget(session)
      rescue StoreFailed
        raise
      rescue StandardError => e
        log.warn("Your own code does not run yet for somebody, and is tried again: #{Log.describe(e)}")
      end

      def with_devices
        @lock.synchronize { @members.values }.flat_map(&:with_devices)
      end
    end
  end
end
