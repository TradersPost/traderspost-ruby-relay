require 'puma'
require 'puma/server'
require 'rack'
require_relative 'api'
require_relative 'calls'
require_relative 'log'
require_relative 'people'
require_relative 'room'
require_relative 'sign_in'
require_relative 'tickets'
require_relative 'times'
require_relative 'vault'

module TradersPost
  module Relay
    # The server of an app. It connects to nothing before it is needed.
    #
    # It is a Rack app, and one program that keeps running: {#listen} starts it. In a web server of your own it needs
    # one process with threads, and Rack's full hijack, as Puma has. Call {#stop} at the end there.
    class Server
      # Any page may ask, as only the client has a token. There are no cookies.
      ANY_PAGE = { 'access-control-allow-origin' => '*', 'access-control-expose-headers' => '*' }.freeze
      LONGEST_STOP = 30
      THREADS = 64

      # @param name [String] what people see when they allow the app
      # @param api [String] the address of TradersPost
      # @param address [String] the public address of this server
      # @param client_addresses [Array<String>] where a sign-in may go back to
      # @param allowed [Array<Array(String, Regexp)>] the calls the client may make, each a method and a pattern that
      #   has to match the whole path. Anything else is refused.
      # @param scopes [Array<String>] what the client may ask for, see `TradersPost::Scope`
      # @param store [#get, nil] keeps the sign-ins, so that they are still there after this server slept or started
      #   again, and shares them between processes. Without one they are in memory, which is for your own computer.
      #   {MemoryStore} says what it has to do.
      # @param secret [String, nil] encrypts what goes into the store: 32 characters or more, and the same in every
      #   process. With another one people sign in again.
      # @param always_on [Boolean] keeps your own code running for everybody who is signed in, with no client
      #   connected. It needs a host that does not sleep. Without it your own code runs while a client of the person is
      #   connected, and then this server holds nothing open and can sleep.
      # @param start [#call, nil] `(who)`: called when your own code begins for a person, before anything is heard:
      #   each time a client connects after there was none, and with `always_on` at the sign-in and when a process
      #   starts. Call {Person#subscribe} in it. With more than one process it runs in one of them.
      # @param happened [#call, nil] `(who, event, stop)`: called with what {Person#subscribe} asked for, one after the
      #   other. For one person it is never called twice at a time. {Stop} says when your own code must stop for the
      #   person, as another process may go on with it.
      # @param before [#call, nil] `(change)`: called before the client changes something. It can change the body of the
      #   {Change}, or raise {Refused}.
      # @param after [#call, nil] `(change)`: called when TradersPost answered
      # @param logger [Logger, nil] what goes wrong is written here; on the error output without it
      # @param times [Times] only the tests give it
      def initialize(name:, api:, address:, client_addresses:, allowed:, scopes:, store: nil, secret: nil,
                     always_on: false, start: nil, happened: nil, before: nil, after: nil,
                     logger: nil, times: Times.new)
        address = address.chomp('/')
        @log = logger || Log.default
        api = Api.new(api)
        vault = Vault.new(store, secret, times, @log)
        @people = People.new(api, vault, times, @log, always_on: always_on, start: start, happened: happened)
        about = { name: name, address: address, client_addresses: client_addresses, scopes: scopes }
        @sign_in = SignIn.new(api, vault, @people.sessions, times, @log, **about) { |session| came(session) }
        @tickets = Tickets.new(@people, address)
        @calls = Calls.new(@people, @tickets, allowed: allowed, before: before, after: after)
        @own = []
      end

      # Adds a call of your own for people who are signed in. The block gets the `Rack::Request` and the {Person}, and
      # gives a Rack answer, such as that of {Relay.json}.
      #
      #   server.handle('GET /hello') { |request, who| TradersPost::Relay.json({ hello: who.name }) }
      #
      # In `GET /notes/{id}` the id is `request.params['id']`.
      def handle(call, &answer)
        method, path = call.split(' ', 2)
        pattern = Regexp.escape(path).gsub(/\\\{(\w+)\\\}/, '(?<\1>[^/]+)')
        @own << [method, /\A#{pattern}\z/, answer]
      end

      # Listens until the process is told to stop. Then it ends the connections, and returns when your own code has
      # stopped for everybody, so another process can go on with it soon. The block is called when it listens.
      def listen(host, port)
        Room.open_more_files
        puma = web_server
        puma.add_tcp_listener(host, port)
        told = Thread::Queue.new
        %w[INT TERM].each { |signal| trap(signal) { told << signal } }
        puma.run
        yield if block_given?
        told.pop
        # The calls that are under way get their answer first.
        till = now + LONGEST_STOP
        ended = [Thread.new { puma.stop(true) }, Thread.new { stop }].map { |one| one.join([till - now, 0].max) }
        @log.error('The server stops, and something was still running.') unless ended.all?
      end

      # Ends the live connections and your own code.
      def stop
        @people.stop
      end

      # Answers a request, as Rack wants it.
      def call(env)
        request = Rack::Request.new(env)
        asks = request.options? && request.get_header('HTTP_ACCESS_CONTROL_REQUEST_METHOD')
        status, headers, body = asks ? may_ask(request) : answer(request)
        # One that wanted a WebSocket and did not get it would hold an open file for a minute. Puma closes when the
        # request says so, and not when the answer does.
        env['HTTP_CONNECTION'] = 'close' if env['HTTP_UPGRADE'] && status != 101

        [status, headers.merge(ANY_PAGE), body]
      end

      private

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # It writes no log: an address of a sign-in has a code in it. What is larger than a call may be is not taken at
      # all.
      def web_server
        Puma::Server.new(self, nil, min_threads: 0, max_threads: THREADS, environment: 'production',
                                    http_content_length_limit: 2 * Calls::LARGEST, log_writer: Puma::LogWriter.null)
      end

      # With always_on your own code starts at the sign-in, and not only when the client first asks for something.
      def came(session)
        return unless @people.always_on

        Thread.new do
          @people.joined(session)
        rescue StandardError => e
          @log.warn("Your own code does not run yet for somebody who signed in, and is tried again: #{Log.describe(e)}")
        end
      end

      def may_ask(request)
        [204, {
          'access-control-allow-methods' => 'GET, POST, PUT, PATCH, DELETE',
          'access-control-allow-headers' => request.get_header('HTTP_ACCESS_CONTROL_REQUEST_HEADERS').to_s,
          'access-control-max-age' => '600'
        }, []]
      end

      def answer(request)
        route(request)
      rescue StoreFailed => e
        @log.warn("The store did not answer: #{e.reason}")
        e.answer
      rescue Refused => e
        e.answer
      rescue TradersPost::Error => e
        failed(e).answer
      rescue StandardError, NotImplementedError => e
        @log.error("A request failed: #{Log.describe(e)}")
        Refused.new(500, 'failed', 'This did not work.').answer
      end

      # TradersPost refused a call of your own, or did not answer.
      def failed(error)
        return error.cause if error.cause.is_a?(Refused) # the sign-in has just ended: the SDK wraps what the relay said

        status = error.is_a?(ApiError) && error.status.to_i >= 400 ? error.status : 502
        @log.warn("TradersPost did not do what was asked: #{error.message}")

        Refused.new(status, 'traderspost_failed', 'TradersPost did not do this.')
      end

      # The path is as it came: it is not decoded and no dots are resolved.
      def route(request)
        path = request.path_info
        return @calls.pass_on(request) if path.start_with?('/v1/')

        case "#{request.request_method} #{path}"
        when 'GET /.well-known/oauth-authorization-server' then @sign_in.about(request)
        when 'POST /oauth/register' then @sign_in.register(request)
        when 'GET /oauth/authorize' then @sign_in.authorize(request)
        when 'GET /oauth/back' then @sign_in.back(request)
        when 'POST /oauth/token' then @sign_in.token(request)
        when 'POST /oauth/revoke' then @sign_in.revoke(request)
        when %r{\AGET /stream/([^/]+)\z} then @tickets.connect(request, Regexp.last_match(1))
        else own_call(request, path)
        end
      end

      def own_call(request, path)
        @own.each do |method, pattern, answer|
          found = pattern.match(path) if method == request.request_method
          next unless found

          session = @people.sessions.of(request)
          # Renewed here if needed, so that a sign-in that has ended is a 401 and not a failed call.
          session.access_token
          found.named_captures.each do |name, value|
            request.update_param(name, Rack::Utils.unescape_path(value))
          end
          return answer.call(request, @people.joined(session).person)
        end

        raise Refused.new(404, 'not_found', 'There is nothing here.')
      end
    end
  end
end
