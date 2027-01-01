require_relative 'helper'

class SignInTest < RelayTest
  def test_the_client_gets_a_token_of_this_server_and_never_one_of_traderspost
    app = process
    back = app.come_back
    assert back['location'].start_with?("#{CLIENT_ADDRESS}?")
    assert_equal ['mine', 'http://server.test'], AppProcess.query(back).values_at('state', 'iss')
    taken = app.take(AppProcess.query(back)['code']).body
    refute_match(/access-1|refresh/, taken)

    token = app.sign_in
    assert_equal FakeTradersPost::ACCOUNT, app.call('GET', '/v1/account', token).body
    assert_equal '{"hello":"Test account"}', app.call('GET', '/hello', token).body
    # Once more to learn who it is.
    assert_equal ['access-2'] * 3, fake.to('/v1/account').map(&:token)
  end

  def test_a_sign_in_only_goes_back_to_the_client
    app = process
    ['https://evil.test/', 'com.example.app://other', 'http://localhost.evil.test/', 'http://localhost/x',
     ''].each do |at|
      assert_status 400, app.ask(address: at)
    end
    assert_status 302, app.ask(address: 'http://localhost:8081')
  end

  def test_it_never_asks_for_real_money
    asked = process.ask(scope: 'read:account write:trading:live write:trading:paper')
    assert_equal 'read:account write:trading:paper', AppProcess.query(asked)['scope']
  end

  def test_a_code_works_once_and_only_for_who_asked
    app = process
    assert_equal '{"error":"invalid_grant"}', app.take(AppProcess.query(app.come_back)['code'], 'w' * 43).body
    code = AppProcess.query(app.come_back)['code']
    assert_status 200, app.take(code)
    assert_status 400, app.take(code)
  end

  def test_the_person_can_say_no
    app = process
    assert_equal 'access_denied', AppProcess.query(app.come_back({ error: 'access_denied' }))['error']
    assert_status 400, app.call('GET', '/oauth/back?state=invented&code=x')
  end

  def test_signing_out_ends_it_at_traderspost_too
    app = process
    token = app.sign_in
    assert_status 200, app.sign_out(token)
    assert_match(/refresh-1/, fake.to('/oauth/revoke').first.body)
    assert_status 401, app.call('GET', '/v1/account', token)
  end

  def test_it_registers_again_before_traderspost_forgets_it
    app = process
    app.sign_in
    token = app.sign_in
    assert_equal 1, fake.to('/oauth/register').size
    app.times.ahead = TradersPost::Relay::Times::REGISTERED + 1
    app.sign_in
    app.sign_in
    assert_equal 2, fake.to('/oauth/register').size
    app.times.ahead = TradersPost::Relay::Times::SESSION + 1
    assert_status 401, app.call('GET', '/v1/account', token)
  end

  def test_a_page_of_the_client_may_ask
    at = URI(process.address)
    asks = Net::HTTP::Options.new('/v1/account', 'access-control-request-method' => 'GET',
                                                 'access-control-request-headers' => 'authorization')
    answer = Net::HTTP.start(at.host, at.port) { |http| http.request(asks) }
    assert_status 204, answer
    assert_equal ['*', 'authorization'], [answer['access-control-allow-origin'], answer['access-control-allow-headers']]
  end
end
