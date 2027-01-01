require 'minitest/autorun'
require 'net/http'
require 'traderspost/relay'
require_relative 'fake_traderspost'

CLIENT_ADDRESS = 'com.example.app://signed-in'.freeze
VERIFIER = ('v' * 43).freeze
SECRET = '0123456789abcdef0123456789abcdef'.freeze
ALLOWED = [['GET', %r{/v1(/[A-Za-z0-9%][A-Za-z0-9._~:=!%-]*)+}], ['POST', %r{/v1/streaming/sessions}]].freeze
ORDERS = ['POST', %r{/v1/connection-accounts/[^/]+/orders}].freeze

# One process of an app, and its client. Those with the same store and secret share the sign-ins.
class AppProcess
  attr_reader :relay, :log, :times, :address

  def initialize(fake, store: nil, secret: SECRET, times: {}, **options)
    @issuer = fake.address
    @log = StringIO.new
    @times = TradersPost::Relay::Times.new(**times)
    web = Web.new(->(env) { @relay.call(env) })
    @web = web
    @address = web.address
    @relay = TradersPost::Relay::Server.new(
      name: 'test', api: fake.address, address: 'http://server.test', client_addresses: [CLIENT_ADDRESS, 'http://localhost/'],
      allowed: ALLOWED, scopes: %w[read:account read:trading write:trading:paper stream:market stream:trading],
      store: store, secret: store && secret, logger: Logger.new(@log), times: @times, **options
    )
    @relay.handle('GET /hello') { |_, who| TradersPost::Relay.json({ hello: who.client.account.get.name }) }
    @relay.handle('GET /notes/{id}') { |request, _| TradersPost::Relay.json({ id: request.params['id'] }) }
  end

  def call(method, path, token = nil, body = nil)
    at = URI(address)
    call = Net::HTTPGenericRequest.new(method, method != 'GET', true, path)
    call['authorization'] = "Bearer #{token}" if token
    call['idempotency-key'] = 'one'
    call.body = body.to_s if method != 'GET'
    call['content-type'] = 'application/json'

    Net::HTTP.start(at.host, at.port) { |http| http.request(call) }
  end

  def ask(address: CLIENT_ADDRESS, scope: 'read:account')
    call('GET', "/oauth/authorize?#{URI.encode_www_form(
      redirect_uri: address, state: 'mine', scope: scope, code_challenge_method: 'S256',
      code_challenge: TradersPost::OAuth.code_challenge(VERIFIER)
    )}")
  end

  def come_back(answer = { code: 'tp-code' })
    state = AppProcess.query(ask)['state']

    call('GET', "/oauth/back?#{URI.encode_www_form({ state: state, iss: @issuer, **answer })}")
  end

  def take(code, verifier = VERIFIER)
    call('POST', '/oauth/token', nil,
         URI.encode_www_form(code: code, redirect_uri: CLIENT_ADDRESS, code_verifier: verifier))
  end

  def sign_in
    JSON.parse(take(AppProcess.query(come_back)['code']).body).fetch('access_token')
  end

  def sign_out(token)
    call('POST', '/oauth/revoke', nil, URI.encode_www_form(token: token))
  end

  def self.query(answer)
    raise "Not sent on: #{answer.code} #{answer.body}" unless answer.code == '302'

    URI.decode_www_form(answer['location'].split('?', 2).last).to_h
  end

  def people
    @relay.instance_variable_get(:@people)
  end

  def endpoints(token)
    JSON.parse(call('POST', '/v1/streaming/sessions', token, '{}').body).fetch('endpoints')
  end

  # A device with the client of the app.
  def phone(token, endpoint)
    Phone.to(self, endpoint, endpoints(token)[endpoint]['ticket']).tap do |phone|
      raise 'No hello' unless phone.next['type'] == 'hello'
    end
  end

  def stop
    @relay.stop
    @web.stop
  end
end

class Phone < LiveSocket
  def self.to(process, endpoint, ticket)
    at = URI(process.address)
    wire = ClientWire.new("ws://#{at.host}:#{at.port}/stream/#{endpoint}")
    driver = WebSocket::Driver.client(wire, protocols: ['traderspost.v1', "ticket.#{ticket}"])

    new(TCPSocket.new(at.host, at.port), driver, wire.out).begin
  end

  def subscribe(command)
    say(command.merge(op: 'subscribe', id: 'mine'))
    got = self.next
    raise "It was not subscribed: #{got}" unless got.values_at('type', 'id') == %w[subscribed mine]

    got['subscription_id']
  end
end

class RelayTest < Minitest::Test
  attr_reader :fake

  def setup
    @fake = FakeTradersPost.new
    @processes = []
    @logs = []
  end

  def teardown
    @processes.each(&:stop)
    fake.web.stop
    return if passed?

    @logs.each { |log| warn log.string }
  end

  def process(**options)
    AppProcess.new(fake, **options).tap do |one|
      @processes << one
      @logs << one.log
    end
  end

  # Ends one before the test does.
  def stop(process)
    @processes.delete(process)
    process.stop
  end

  def assert_status(status, answer)
    assert_equal status, answer.code.to_i, answer.body
  end

  def order(*subscriptions)
    { type: 'order', subscriptions: subscriptions, context: { connection_account_id: 'a', mode: 'paper' },
      channel: 'orders', event: 'filled', seq: 70, data: {} }
  end

  # Waits until the block says yes.
  def wait_until(what, seconds = 5)
    (seconds * 100).times do
      return if yield

      sleep 0.01
    end
    flunk "It did not happen: #{what}"
  end
end
