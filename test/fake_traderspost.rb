require 'puma'
require 'puma/server'
require 'rack'
require 'websocket/driver'

# A web server of the tests, on a free port.
class Web
  attr_reader :address

  def initialize(app)
    @puma = Puma::Server.new(app, nil, min_threads: 0, max_threads: 32, environment: 'production',
                                       log_writer: Puma::LogWriter.null)
    @address = "http://127.0.0.1:#{@puma.add_tcp_listener('127.0.0.1', 0).addr[1]}"
    @puma.run
  end

  def stop
    @puma.stop(true)
  end
end

# Takes the next thing of a queue, and nil when none comes. Ruby 3.1 cannot do that by itself.
def soon(queue, seconds = 5)
  Timeout.timeout(seconds) { queue.pop }
rescue Timeout::Error
  nil
end

# One end of a WebSocket, with a thread that reads.
class LiveSocket
  attr_reader :heard, :closed_with

  def initialize(io, driver, out)
    @io = io
    @driver = driver
    @out = out
    @lock = Monitor.new
    @heard = Thread::Queue.new
    @over = Thread::Queue.new
    driver.on(:message) { |message| @heard << JSON.parse(message.data) }
    driver.on(:close) { |close| @closed_with = close.code }
  end

  def begin
    @lock.synchronize do
      @driver.start
      send_out
    end
    @thread = Thread.new { read }
    self
  end

  def say(message)
    @lock.synchronize do
      @driver.text(JSON.generate(message))
      send_out
    end
  end

  def close(code = 1000, reason = '')
    @lock.synchronize do
      @driver.close(reason, code)
      send_out
    end
  end

  # Without a word.
  def cut
    @io.close
  rescue IOError
    nil
  end

  # Waits for the end, and says with which code.
  def over(seconds = 5)
    @over.close if soon(@over, seconds)
    raise 'It is still open.' unless @over.closed?

    closed_with
  end

  def next(seconds = 5)
    soon(@heard, seconds) || raise("There was no message. It closed with #{closed_with.inspect}.")
  end

  private

  def send_out
    @io.write(@out.slice!(0..)) unless @out.empty?
  end

  def read
    loop do
      chunk = @io.readpartial(16_384)
      @lock.synchronize do
        @driver.parse(chunk)
        send_out
      end
      break if @closed_with
    end
  rescue IOError, SystemCallError
    nil
  ensure
    cut
    @over << true
  end
end

# What the driver of a socket writes to: `url` is for a client, and `env` for a server.
module Writes
  def out
    @out ||= String.new(encoding: Encoding::BINARY)
  end

  def write(data)
    out << data
  end
end
ClientWire = Struct.new(:url) { include Writes }
ServerWire = Struct.new(:env) { include Writes }

# Answers as TradersPost does. Each sign-in and each renewal gives new tokens, and a refresh token works once.
class FakeTradersPost
  ACCOUNT = '{"id": "00000000-0000-4000-b000-000000000001", "name": "Test account", "status": "paid", ' \
            '"timezone": "America/New_York", "is_active": true}'.freeze
  Call = Struct.new(:verb, :path, :query, :token, :body, :idempotency_key)

  # What the next calls do. A renewal waits for `hold`. `lost` takes a renewal, and loses the answer.
  attr_accessor :hold, :lasts, :silent, :busy, :closed, :lost, :web
  attr_reader :calls, :refresh_tokens, :refused

  def initialize
    @lock = Mutex.new
    @calls = []
    @refresh_tokens = {}
    @refused = {} # tokens that the live data no longer takes
    @sockets = []
    @count = 0
    @lasts = 3600
    @web = Web.new(self)
  end

  def address
    web.address
  end

  def to(path)
    @lock.synchronize { @calls.select { |one| one.path == path } }
  end

  def call(env)
    request = Rack::Request.new(env)
    path = request.path_info
    body = request.body&.read.to_s
    token = request.get_header('HTTP_AUTHORIZATION').to_s.split.last
    return accept(env, path.delete_prefix('/live/'), token) if path.start_with?('/live/')

    @lock.synchronize do
      @calls << Call.new(request.request_method, path, request.query_string, token, body,
                         request.get_header('HTTP_IDEMPOTENCY_KEY'))
      answer(env, path, body, token)
    end
  end

  # The open connection of an endpoint that came as number `n`, from 1.
  def socket(endpoint, number = 1)
    500.times do
      found = connections(endpoint)[number - 1]
      return found if found

      sleep 0.01
    end
    raise "There is no connection #{number} to #{endpoint}."
  end

  def connections(endpoint)
    @lock.synchronize { @sockets.select { |one| one.endpoint == endpoint } }
  end

  # TradersPost at the other end of a live connection.
  class Upstream < LiveSocket
    attr_accessor :endpoint, :token, :refuses

    # The next command of a kind, with the id it was given.
    def asked(operation)
      loop do
        command = self.next
        return command if command['op'] == operation
      end
    end
  end

  private

  def answer(env, path, body, token)
    form = URI.decode_www_form(body).to_h if path == '/oauth/token'
    renewal = form && form['grant_type'] == 'refresh_token'
    case path
    when '/.well-known/oauth-authorization-server' then json(about)
    when '/oauth/register' then json({ client_id: 'tp-app' }, 201)
    when '/oauth/revoke' then [200, {}, []]
    when '/oauth/token' then tokens(env, form, renewal)
    else
      return nothing(env) if silent
      return refusal if closed || refused[token]

      data(path, env, token)
    end
  end

  def data(path, env, token)
    case path
    when '/v1/account' then [200, { 'content-type' => 'application/json' }, [ACCOUNT]]
    when '/v1/streaming/sessions' then json(session(token), 201)
    when %r{/orders\z} then json({ order: { id: 'o1' } }, 201)
    else json({ asked: "#{path}#{"?#{env['QUERY_STRING']}" unless env['QUERY_STRING'].empty?}" })
    end
  end

  def about
    { issuer: address, authorization_endpoint: "#{address}/oauth/authorize", token_endpoint: "#{address}/oauth/token",
      registration_endpoint: "#{address}/oauth/register", revocation_endpoint: "#{address}/oauth/revoke" }
  end

  def tokens(env, form, renewal)
    hold&.pop if renewal
    return nothing(env) if silent && renewal
    return json({ error: 'temporarily_unavailable' }, 429) if renewal && busy
    return json({ error: 'invalid_grant' }, 400) if renewal && !@refresh_tokens.delete(form['refresh_token'])

    @count += 1
    @refresh_tokens["refresh-#{@count}"] = true
    return nothing(env) if lost

    json({ access_token: "access-#{@count}", refresh_token: "refresh-#{@count}", expires_in: lasts,
           scope: 'read:account' })
  end

  def session(token)
    at = lambda do |name|
      { url: "#{address.sub('http', 'ws')}/live/#{name}", ticket: token, expires_at: '2099-01-01T00:00:00Z' }
    end

    { subprotocol: 'traderspost.v1', endpoints: { market: at['market'], trading: at['trading'] }, accounts: [],
      extra: 1, limits: { max_connections: 2, max_subscriptions: 25, max_symbols: 100, max_message_bytes: 16_384 } }
  end

  def refusal
    [401, { 'content-type' => 'application/problem+json' },
     ['{"type": "about:blank", "title": "Unauthorized", "status": 401, "code": "unauthorized", "detail": "Over."}']]
  end

  # Closes the connection without an answer.
  def nothing(env)
    env['rack.hijack'].call.close
    [200, {}, []]
  end

  def json(body, status = 200)
    [status, { 'content-type' => 'application/json' }, [JSON.generate(body)]]
  end

  def accept(env, endpoint, token)
    wire = ServerWire.new(env)
    driver = WebSocket::Driver.rack(wire, protocols: ['traderspost.v1'])
    socket = Upstream.new(env['rack.hijack'].call, driver, wire.out)
    socket.endpoint = endpoint
    socket.token = token
    subscribes(socket, driver)
    socket.begin
    socket.say(type: 'hello', protocol: 'traderspost.stream.v1', session_id: 'theirs', accounts: [], sources: [],
               expires_at: '2099-01-01T00:00:00Z')
    @lock.synchronize { @sockets << socket }
    [200, {}, []]
  end

  def subscribes(socket, driver)
    count = 0
    driver.on(:message) do |message|
      command = JSON.parse(message.data)
      next unless command['op'] == 'subscribe'

      if Array(command['symbols']).include?('NONE')
        next socket.say(type: 'error', id: command['id'], code: 'invalid_symbols', message: 'There is no such symbol.')
      end

      count += 1
      socket.say(type: 'subscribed', id: command['id'], subscription_id: "theirs-#{count}", accounts: [], sources: [],
                 channels: command['channels'])
    end
  end
end
