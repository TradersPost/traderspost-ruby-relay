require 'json'
require 'securerandom'
require 'time'
require 'websocket/driver'

module TradersPost
  module Relay
    # The connection of a device. What is read and written is on the thread of {Sockets}; any thread may call {#write},
    # {#greet} and {#finish}.
    # @api private
    class Device
      # The close codes of the stream of TradersPost.
      CLOSED = 1000
      PROTOCOL = 4400
      SESSION_ENDED = 4401
      REMOVED = 4403
      IDLE = 4410
      RESTART = 4503
      BEHIND = 4509

      SUBPROTOCOL = 'traderspost.v1'.freeze
      # A device shows this often that it may still see the account: TradersPost is asked with the token of that device.
      LASTS = 15 * 60
      # A device pings every 20 seconds or so.
      SILENT = 75
      # How long a device waits for the connection to TradersPost.
      HELLO = 10
      # What a device may be behind before it is cut off. It then connects again and gets a snapshot.
      MOST_UNSENT = 1024
      SLOWEST_WRITE = 10
      # How long it has to hear why it is disconnected.
      PARTING = 2
      # TradersPost answers a repeated resync within 5 seconds with a refusal, and so does this server.
      RESYNC_EVERY = 5
      LARGEST_COMMAND = 32 * 1024
      READ = 16 * 1024

      # What the driver writes to.
      Wire = Struct.new(:env, :out) do
        def write(data)
          out << data
        end
      end

      attr_reader :session, :endpoint
      # By what the device calls them. They belong to the line, and its lock is for them.
      attr_reader :subscriptions

      # The block takes a ticket: it gives the sign-in of it, or nil.
      def initialize(env, endpoint, session, member, people, &ticket)
        @endpoint = endpoint
        @session = session
        @member = member
        @sockets = people.sockets
        @log = people.log
        @ticket = ticket
        @subscriptions = {}
        @count = 0
        @numbers = Hash.new(0)
        @lock = Mutex.new # for the next three
        @unsent = []
        @greeted = false
        @finished = nil
        @wire = Wire.new(env, String.new(encoding: Encoding::BINARY))
        @driver = WebSocket::Driver.rack(@wire, protocols: [SUBPROTOCOL], max_length: LARGEST_COMMAND)
        @driver.on(:message) { |message| heard(message.data) }
        @driver.on(:close) { @over = true }
        @came = @seen = now
        @good_till = now + LASTS
      end

      # --- From any thread ---

      # It never waits: one slow device must not hold up the others.
      def write(frame)
        text = JSON.generate(frame)
        fits = @lock.synchronize do
          return if @finished

          @unsent << text if @unsent.size < MOST_UNSENT
        end
        fits ? @sockets.wake(self) : finish(BEHIND, 'slow_consumer')
      end

      # With what TradersPost said when it greeted this server.
      def greet(hello)
        @lock.synchronize do
          return if @greeted

          @greeted = true
        end
        write(hello.merge('session_id' => SecureRandom.urlsafe_base64(16), 'expires_at' => Device.time(LASTS)))
      end

      # Disconnects it. The first reason counts.
      def finish(code, reason)
        @lock.synchronize do
          return if @finished

          @finished = [code, reason]
          @unsent.clear
        end
        @sockets.wake(self)
      end

      # Gives orders and positions the next number of their account. Each device has numbers of its own, without the
      # gaps that the messages of others would leave. The parts of a snapshot share one. The lock of the line is for
      # this.
      def numbered(frame)
        return frame unless frame['seq']

        context = frame['context'].is_a?(Hash) ? frame['context'] : {}
        key = [context['connection_account_id'], context['mode'], frame['channel']]
        @numbers[key] += 1 if frame['part'].to_i < 2

        frame.merge('seq' => @numbers[key])
      end

      def self.time(from_now = 0)
        (Time.now.utc + from_now).iso8601(3)
      end

      # --- On the thread of the devices ---

      def open(monitor)
        @monitor = monitor
        monitor.value = self
        @driver.start
        flush
      end

      # There is something to read, or it can be written to again.
      def ready
        read if @monitor.readable?
        flush
      end

      def flush
        return if @monitor.nil? || @monitor.closed?

        part if @finished && !@parting
        until (@wire.out.empty? && !filled?) || blocked?; end
        return gone if @over && @wire.out.empty?

        @monitor.interests = @wire.out.empty? ? :r : :rw unless @monitor.closed?
      end

      # Once a second.
      def look
        return gone if (@parting && now - @parting > PARTING) || (@blocked && now - @blocked > SLOWEST_WRITE)
        return finish(RESTART, 'going_away') if !@greeted && now - @came > HELLO
        return finish(SESSION_ENDED, 'session_expired') if now > @good_till

        finish(CLOSED, '') if now - @seen > SILENT
      end

      # The connection is closed.
      def gone
        leave
        return if @monitor.nil? || @monitor.closed?

        io = @monitor.io
        @monitor.close
        @sockets.remove(self)
        io.close
      end

      # Nothing is for it any more.
      def leave
        return if @left

        @left = true
        @member.leave(self)
      end

      private

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def read
        chunk = @monitor.io.read_nonblock(READ, exception: false)
        return if chunk == :wait_readable
        return gone if chunk.nil?

        @seen = now
        @driver.parse(chunk)
      end

      # Puts the next messages in what is written, and says whether there were any.
      def filled?
        texts = @lock.synchronize { @unsent.shift(64) }
        texts.each { |text| @driver.text(text) }

        !texts.empty?
      end

      # Writes as much as there is room for, and says whether that was not all.
      def blocked?
        return false if @wire.out.empty?

        sent = @monitor.io.write_nonblock(@wire.out, exception: false)
        if sent == :wait_writable
          @blocked ||= now
          return true
        end
        @blocked = nil
        @wire.out = @wire.out.byteslice(sent..)

        false
      end

      # Says why before it closes, as TradersPost does.
      def part
        @parting = now
        leave
        code, reason = @finished
        unless code == CLOSED
          goodbye = { type: 'goodbye', ts: Device.time, reason: reason }
          goodbye[:reconnect_after_ms] = 1000 if code == RESTART
          @driver.text(JSON.generate(goodbye))
        end
        @driver.close(reason, code)
      end

      # --- What the device asks ---

      def heard(text)
        return if @finished

        asked = JSON.parse(text)
        raise JSON::ParserError, 'It is not a command.' unless asked.is_a?(Hash)

        obey(asked)
      rescue JSON::ParserError, EncodingError, TypeError
        finish(PROTOCOL, 'protocol_error')
      end

      def obey(asked)
        id = asked['id']
        case asked['op']
        when 'ping' then say('pong', id)
        when 'visibility' then nil
        when 'reauthorize' then reauthorize(id, asked['ticket'])
        when 'subscribe' then subscribe(id, asked)
        when 'unsubscribe', 'resync' then change(asked['op'], id, asked['subscription_id'])
        else refuse(id, 'invalid_command', 'This server does not know this command.')
        end
      end

      def line
        @member.line_of(self)
      end

      def subscribe(id, asked)
        spec = asked.except('op', 'id').transform_keys(&:to_sym)
        spec.delete(:accounts) if spec[:accounts] == 'all' # the same as none
        finish(RESTART, 'going_away') unless line.subscribe(self, "sub-#{@count += 1}", id, spec)
      rescue InvalidArgumentError
        refuse(id, 'validation_failed', 'Quotes and bars need symbols, and bars a timeframe.')
      end

      def change(operation, id, which)
        one = @subscriptions[which]
        if one.nil?
          refuse(id, 'not_found', 'There is no such subscription.')
        elsif operation == 'unsubscribe'
          line.unsubscribe(one)
          say('unsubscribed', id, subscription_id: one.id)
        elsif one.resynced && now - one.resynced < RESYNC_EVERY
          refuse(id, 'rate_limited', 'Wait 5 seconds between two of these.')
        else
          one.resynced = now
          finish(RESTART, 'going_away') unless line.resync(one)
        end
      end

      # It asks the store, and the others do not wait for that.
      def reauthorize(id, ticket)
        return refuse(id, 'rate_limited', 'Wait for the answer to the last one.') if @asking&.alive?

        @asking = Thread.new do
          if @ticket.call(ticket, endpoint).equal?(session)
            @good_till = now + LASTS
            say('reauthorized', id, expires_at: Device.time(LASTS))
          else
            refuse(id, 'invalid_ticket', 'Open a new streaming session.')
          end
        rescue StandardError => e
          @log.warn("A device could not show that it is still signed in: #{Log.describe(e)}")
          refuse(id, 'invalid_ticket', 'Open a new streaming session.')
        end
      end

      def say(type, id, more = {})
        write({ type: type, ts: Device.time, id: id }.compact.merge(more))
      end

      def refuse(id, code, message)
        say('error', id, code: code, message: message)
      end
    end
  end
end
