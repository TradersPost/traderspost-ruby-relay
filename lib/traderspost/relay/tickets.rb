require 'json'
require 'securerandom'
require 'websocket/driver'
require_relative 'device'
require_relative 'refused'
require_relative 'sessions'

module TradersPost
  module Relay
    # How a device gets to its live data: a call that gives tickets, and a connection for each ticket.
    # @api private
    class Tickets
      # A ticket opens one connection, soon after it was given.
      LASTS = 60

      def initialize(people, address)
        @people = people
        @at = address.sub(/\Ahttp/, 'ws')
      end

      # Answers the call that opens the live data. It went to TradersPost with the token of the device, so somebody who
      # lost access gets no further. Here the addresses and the tickets of TradersPost are replaced by those of this
      # server.
      def give(session, content)
        body = JSON.parse(content)
        ends = @people.times.now + LASTS
        body['endpoints'].each do |name, endpoint|
          secret = SecureRandom.urlsafe_base64(32)
          # In the store, as the connection can go to another process than the question.
          @people.vault.save("ticket/#{Sessions.key(secret)}", { session: session.key, endpoint: name }, ends)
          endpoint.merge!('url' => "#{@at}/stream/#{name}", 'ticket' => secret,
                          'expires_at' => Time.at(ends).utc.iso8601(3))
        end

        Relay.json(body, 201, 'cache-control' => 'no-store')
      end

      # Where a device connects. A browser can send the ticket only as a protocol, and others send a header. It is not a
      # cookie, so any page may ask.
      def connect(request, endpoint)
        unless WebSocket::Driver.websocket?(request.env) && request.env['rack.hijack']
          raise Refused.new(426, 'upgrade_required', 'This is for a WebSocket.')
        end
        raise Full unless @people.room.for_devices?(@people.sockets.size)

        session = take(secret_of(request), endpoint.to_sym)
        raise Refused.new(401, 'unauthorized', 'Open a new streaming session.') unless session

        serve(request.env, endpoint.to_sym, session)
      end

      private

      def secret_of(request)
        protocols = request.get_header('HTTP_SEC_WEBSOCKET_PROTOCOL').to_s.split(/\s*,\s*/)
        found = protocols.find { |one| one.start_with?('ticket.') }

        found ? found.delete_prefix('ticket.') : request.get_header('HTTP_AUTHORIZATION').to_s.split(' ', 2).last
      end

      # Gives the sign-in of a ticket, once, and nil when it is not for this endpoint or too old, or the person signed
      # out.
      def take(secret, endpoint)
        one = @people.vault.take("ticket/#{Sessions.key(secret)}")

        @people.sessions.find(one[:session], now: true) if one && one[:endpoint] == endpoint.to_s
      end

      def serve(env, endpoint, session)
        member = @people.joined(session)
        device = Device.new(env, endpoint, session, member, @people, &method(:take))
        @people.watch
        member.arrive(device)
        begin
          @people.sockets.add(device, env['rack.hijack'].call.to_io)
        rescue StandardError
          device.leave
          raise
        end

        [101, {}, []] # the connection is no longer the web server's
      rescue ThreadError
        raise Full
      end
    end
  end
end
