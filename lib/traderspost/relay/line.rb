require 'securerandom'
require 'traderspost'
require_relative 'device'
require_relative 'log'
require_relative 'stop'

module TradersPost
  module Relay
    # One connection to TradersPost, for one kind of data of one person.
    #
    # All of their devices on this process and your own code share it. What a device subscribes to stays its own, so
    # TradersPost sends each its own snapshot. Your own code gets the events of the SDK, and the devices get the
    # messages as they came.
    # @api private
    class Line
      # The SDK ends a stream when the only subscription was refused, as nothing would come any more. Here the next
      # device may ask for something else.
      class Upstream < Stream
        attr_writer :poll_interval

        def fail_if_nothing_is_left!(_error) end
      end

      LONGEST_WAIT = 30
      # How often the SDK looks whether something was asked, in seconds: right after a device came, and otherwise. Each
      # look costs a little, and with hundreds of people it is a lot. What TradersPost sends is read at once anyway.
      SOON = 0.05
      LATER = 0.25
      NEW = 5
      # The SDK wants a subscription to make a stream. This one is taken back before the stream starts.
      STAND_INS = { market: [:market, ['AAPL']], trading: [:trading, true], events: [:app_events, true] }.freeze

      # Something that a device subscribed to. `id` is what the device calls it, `asked` the id of its command, and
      # `upstream` what the SDK calls it. A resync gives it another one.
      Subscription = Struct.new(:device, :id, :asked, :spec, :upstream, :again, :resynced, keyword_init: true)

      # Raises the error of the SDK when this cannot be subscribed to.
      def self.check(client, endpoint, spec)
        option, = STAND_INS.fetch(endpoint) { raise ArgumentError, 'The endpoint is :market, :trading or :events.' }
        Stream.new(client, option => spec)
      end

      def initialize(member, endpoint)
        @member = member
        @endpoint = endpoint
        @people = member.people
        @log = @people.log
        @client = @people.api.client { token }
        @stop = Stop.new
        @lock = Mutex.new # for what follows
        @devices = {}.compare_by_identity
        @last_left = -Float::INFINITY
        @asked = {} # by the id of the SDK: a subscription of a device, or :own
        @known = {} # the same by the id that TradersPost gave them
        @thread = Thread.new { run }
      end

      def stop
        @stop.request
        stream = @lock.synchronize { @stream }
        # It waits for the threads of the SDK, and nobody here has to.
        Thread.new { stream.stop } if stream
      end

      # --- For the person, who has the lock of theirs ---

      def join(device)
        @lock.synchronize do
          @devices[device] = true
          hurry
          device.greet(@hello) if @hello
        end
      end

      def leave(device)
        @lock.synchronize do
          @devices.delete(device)
          device.subscriptions.each_value.to_a.each { |one| withdraw(one) }
          @last_left = @people.times.steady
        end
      end

      def unused?
        @lock.synchronize { @devices.empty? && @people.times.steady - @last_left >= @people.times.linger }
      end

      def sessions
        @lock.synchronize { @devices.keys.map(&:session) }
      end

      # Disconnects the devices, or those of one sign-in.
      def disconnect(code, reason, session = nil)
        @lock.synchronize do
          @devices.each_key { |device| device.finish(code, reason) if session.nil? || device.session.equal?(session) }
          next if session

          # What TradersPost called them ends with the connection.
          @known.clear
          @hello = nil
        end
      end

      def subscribe_own(spec)
        @lock.synchronize { ask_own(spec) if @stream }
      rescue InvalidArgumentError
        nil # the stream has just ended, and the next one asks for it
      end

      def unsubscribe_own
        @lock.synchronize do
          @asked.each { |id, one| @stream&.unsubscribe(id) if one == :own }
          [@asked, @known].each { |all| all.delete_if { |_, one| one == :own } }
        end
      end

      # --- For the devices ---

      def subscribe(device, id, asked, spec)
        @lock.synchronize { asked?(Subscription.new(device: device, id: id, asked: asked, spec: spec)) }
      end

      def unsubscribe(one)
        @lock.synchronize { withdraw(one) }
      end

      # Subscribes once more, which brings a snapshot for this device alone.
      def resync(one)
        @lock.synchronize do
          withdraw(one)
          one.again = true
          asked?(one)
        end
      end

      private

      def token
        token, session = @member.token
        # The sign-in whose token this connection is opened with.
        @lock.synchronize { @using = session }

        token
      end

      # Keeps the connection. The SDK connects again by itself, and this does when the SDK gives up, such as when the
      # sign-in it used is over.
      def run
        failures = 0
        until @stop.requested?
          started = @people.times.steady
          follow
          disconnect(Device::RESTART, 'going_away')
          failures = 0 if @people.times.steady - started > LONGEST_WAIT
          @stop.sleep([LONGEST_WAIT, 2**failures].min)
          failures = [failures + 1, 5].min
        end
      end

      def follow
        open&.each { |event| take(event) }
      rescue TradersPost::Error => e
        return if @stop.requested?

        @log.warn("The #{@endpoint} connection to TradersPost ended: #{e.message}")
        another(e)
      rescue StandardError => e
        @log.error("The #{@endpoint} connection to TradersPost ended: #{Log.describe(e)}")
      ensure
        @lock.synchronize { @stream = nil }
      end

      def open
        option, spec = STAND_INS.fetch(@endpoint)
        @member.opening do
          @lock.synchronize do
            next if @stop.requested?

            @stream = Upstream.new(@client, option => spec, poll_interval: LATER)
            @stream.unsubscribe("#{@endpoint[0]}1")
            hurry unless @devices.empty?
            @asked.clear
            @member.owned(@endpoint).each { |own| ask_own(own) }
            @stream
          end
        end
      end

      # Moves on to another device of the person when TradersPost does not take the sign-in of this one any more.
      def another(error)
        session = @lock.synchronize { @using } or return
        if error.is_a?(AuthenticationError) && error.code
          @people.sessions.forget(session)
        elsif error.is_a?(AuthenticationError) || (error.is_a?(StreamClosedError) && error.close_code == Device::REMOVED)
          @member.last(session) # the stream refused it, and not the API
        end
      end

      # --- What these need the lock for ---

      def hurry
        stream = @stream or return

        stream.poll_interval = SOON
        @people.sockets.after(NEW) { stream.poll_interval = LATER }
      end

      def ask_own(spec)
        @asked[@stream.subscribe(@endpoint, spec)] = :own
      end

      # It says false when the connection was lost.
      def asked?(one)
        return false unless @stream && @hello

        one.upstream = @stream.subscribe(@endpoint, one.spec)
        @asked[one.upstream] = one
        one.device.subscriptions[one.id] = one
        true
      end

      def withdraw(one)
        @stream&.unsubscribe(one.upstream)
        @asked.delete(one.upstream)
        @known.delete_if { |_, other| other.equal?(one) }
        one.device.subscriptions.delete(one.id)
      end

      # --- What TradersPost says ---

      def take(event)
        case event
        when Stream::Notice then lost(event)
        when Stream::Closed then disconnect(Device::IDLE, 'idle') if event.action == :stop
        when Stream::Hello then greet(event)
        when Stream::Subscribed then subscribed(event)
        when Stream::Unsubscribed then unsubscribed(event)
        when Stream::ErrorMessage then refused(event)
        when Stream::Reauthorized, Stream::Pong, Stream::Goodbye, Stream::Modified then nil
        else pass_on(event)
        end
      end

      # The devices would think that they are connected, with prices that are old. They connect again, and get a
      # snapshot.
      def lost(notice)
        return unless notice.kind == :reconnecting

        @log.warn("The #{@endpoint} connection to TradersPost was lost, and is made again: #{notice.error&.message}")
        disconnect(Device::RESTART, 'going_away')
      end

      def greet(event)
        @lock.synchronize do
          @hello = event.raw
          @devices.each_key { |device| device.greet(@hello) }
        end
      end

      def subscribed(event)
        @lock.synchronize do
          one = @asked[event.id] or return
          @known[event.subscription_id] = one
          # After a resync the device has its answer from the first time.
          next if one == :own || one.again

          one.device.write(event.raw.merge('id' => one.asked, 'subscription_id' => one.id))
        end
      end

      # Only one that ended by itself is news: the others were asked for, and are answered already.
      def unsubscribed(event)
        @lock.synchronize do
          one = @known[event.subscription_id] || @asked[event.id]
          next if one.nil? || one == :own

          withdraw(one)
          one.device.write(event.raw.except('id').merge('subscription_id' => one.id))
        end
      end

      def refused(event)
        @lock.synchronize do
          one = @asked[event.id]
          next @log.warn("TradersPost refused something: #{event.message}") if one.nil? || one == :own

          withdraw(one)
          one.device.write(event.raw.merge('id' => one.asked))
        end
      end

      def pass_on(event)
        raw = event.raw
        return unless raw.is_a?(Hash)

        about_all = event.is_a?(Stream::AccessChanged)
        mine = @lock.synchronize do
          next @devices.each_key { |device| device.write(raw) } if about_all

          those = @known.values_at(*raw['subscriptions']).compact
          theirs = those.group_by { |one| one == :own || one.device }
          mine = theirs.delete(true)
          theirs.each { |device, its| device.write(device.numbered(frame(raw, its))) }
          mine
        end
        @member.own.hear(event) if mine
      end

      def frame(raw, those)
        frame = raw.merge('subscriptions' => those.map(&:id))
        # The device asked for it with a resync, and here that was another subscription.
        frame['reason'] = 'client_requested' if those.any?(&:again) && raw.values_at('type',
                                                                                     'reason') == %w[snapshot subscribe]

        frame
      end
    end
  end
end
