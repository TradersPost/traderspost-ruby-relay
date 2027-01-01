require_relative 'line'
require_relative 'own_code'
require_relative 'person'
require_relative 'refused'

module TradersPost
  module Relay
    # A person in this process: their sign-ins, the connections to TradersPost that their devices share, and your own
    # code.
    # @api private
    class Member
      attr_reader :key, :people, :person, :own

      # @param account [Hash] with `id` and `name`
      def initialize(people, key, account)
        @people = people
        @key = key
        @lock = Mutex.new # for what follows. Who needs the lock of a line too takes this one first.
        @sessions = []
        @lines = {}
        @owned = Hash.new { |all, endpoint| all[endpoint] = [] }
        @devices = 0
        @last_left = -Float::INFINITY
        @stopped = false
        @person = Person.new(account_id: account[:id], name: account[:name], client: people.api.client { token.first },
                             &method(:subscribe))
        @own = OwnCode.new(self)
      end

      def add(session)
        @lock.synchronize { @sessions |= [session] }
        own.need if people.always_on
      end

      # @return whether nobody is left
      def remove(session)
        @lock.synchronize do
          @sessions.delete(session)
          @sessions.empty?
        end
      end

      def with_devices
        lines.flat_map(&:sessions).uniq
      end

      # Ends the devices of a sign-in.
      def disconnect(session)
        lines.each { |line| line.disconnect(Device::REMOVED, 'access_removed', session) }
      end

      def stop
        lines = @lock.synchronize do
          @stopped = true
          @lines.values
        end
        lines.each(&:stop)
        own.look
      end

      # --- The token ---

      # One of any sign-in of the person that is not over, and that sign-in.
      def token
        last = SignInEnded.new
        @lock.synchronize { @sessions.dup }.each do |session|
          next people.sessions.drop(session) if session.over?

          return [session.access_token, session]
        rescue SignInEnded => e
          people.sessions.drop(session)
          last = e
        rescue NotReady => e
          last = e
        end

        raise last
      end

      # Puts a sign-in behind the others, so that another one is used first.
      def last(session)
        @lock.synchronize { @sessions.push(session) if @sessions.delete(session) }
      end

      # --- The devices ---

      def arrive(device)
        @lock.synchronize do
          # It can have ended since the device asked.
          raise SignInEnded if @stopped || !@sessions.include?(device.session)
          raise Full unless @lines.key?(device.endpoint) || people.room.for_people?

          line(device.endpoint).join(device)
          @devices += 1
        end
        own.need
      end

      def leave(device)
        @lock.synchronize do
          @lines[device.endpoint]&.leave(device)
          @devices -= 1
          @last_left = people.times.steady
        end
        people.sockets.after(people.times.linger) do
          settle
          own.look
        end
      end

      def line_of(device)
        @lock.synchronize { line(device.endpoint) }
      end

      # Ends the connections to TradersPost that nobody needs.
      def settle
        unused = @lock.synchronize do
          unused, used = @lines.partition { |endpoint, line| @owned[endpoint].empty? && line.unused? }
          @lines = used.to_h
          unused
        end
        unused.map(&:last).each(&:stop)
      end

      # --- Your own code ---

      # Whether your own code must run, here or in another process.
      def wanted?
        @lock.synchronize do
          !@stopped && (people.always_on || @devices.positive? ||
            people.times.steady - @last_left < people.times.linger)
        end
      end

      def owned(endpoint)
        @owned[endpoint]
      end

      # The block opens a stream with what your own code asked for. What it asks for meanwhile comes after that.
      def opening(&)
        @lock.synchronize(&)
      end

      def own_code_ended
        @lock.synchronize do
          @owned.clear
          @lines.each_value(&:unsubscribe_own)
        end
        settle
      end

      private

      def subscribe(endpoint, spec)
        Line.check(person.client, endpoint, spec)
        @lock.synchronize do
          unless own.running?
            people.log.warn('Nothing was subscribed: your own code does not run for this person here. ' \
                            'Subscribe in `start`.')
            return nil
          end

          @owned[endpoint] << spec
          line(endpoint).subscribe_own(spec)
        end
        nil
      end

      def line(endpoint)
        @lines[endpoint] ||= Line.new(self, endpoint)
      end

      def lines
        @lock.synchronize { @lines.values }
      end
    end
  end
end
