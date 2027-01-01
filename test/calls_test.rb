require_relative 'helper'

class CallsTest < RelayTest
  def test_only_allowed_calls_are_passed_on
    app = process
    assert_status 401, app.call('GET', '/v1/account')
    assert_status 401, app.call('GET', '/hello', 'invented')
    token = app.sign_in
    path = '/v1/connection-accounts/abc/positions/BTC%2FUSD?cursor=a%2Fb&limit=5'
    assert_equal path, JSON.parse(app.call('GET', path, token).body)['asked']
    before = fake.calls.size
    assert_status 403, app.call('POST', '/v1/connection-accounts/abc/orders', token)
    assert_status 403, app.call('DELETE', '/v1/strategies/abc', token)
    %w[/v1/%2e%2e/oauth/token /v1//evil /v1/../oauth/token /v1/a/../account].each do |one|
      assert_status 403, app.call('GET', one, token)
    end
    assert_status 404, app.call('GET', '/oauth/../v1/account', token)
    assert_equal before, fake.calls.size
  end

  def test_no_pattern_lets_a_call_lead_elsewhere
    app = process(allowed: [['POST', '/v1/connection-accounts/[^/]+/orders']])
    token = app.sign_in
    assert_status 201, app.call('POST', '/v1/connection-accounts/a..b%2Fc/orders', token)
    sent = fake.calls.size
    %w[.. . %2E%2e a%2F.. ..%2fa a%5C..].each do |part|
      assert_status 403, app.call('POST', "/v1/connection-accounts/#{part}/orders", token)
    end
    assert_equal sent, fake.calls.size
  end

  def test_a_call_of_your_own_can_have_a_part_that_changes
    app = process
    assert_equal '{"id":"a b"}', app.call('GET', '/notes/a%20b', app.sign_in).body
    assert_status 404, app.call('GET', '/notes/a/b', app.sign_in)
  end

  def test_a_call_is_sent_once_even_without_an_answer
    app = process(allowed: [*ALLOWED, ORDERS])
    token = app.sign_in
    app.call('GET', '/v1/account', token)
    fake.silent = true
    %w[POST GET].each do |method|
      answer = app.call(method, '/v1/connection-accounts/a/orders', token, '{"symbol": "AAPL"}')
      assert_status 504, answer
      assert_equal 'no_answer', JSON.parse(answer.body)['code']
    end
    sent = fake.to('/v1/connection-accounts/a/orders')
    assert_equal %w[POST GET], sent.map(&:verb)
    assert_equal ['one', '{"symbol": "AAPL"}'], [sent.first.idempotency_key, sent.first.body]
  end

  def test_calls_that_come_together_share_one_renewal
    app, token = about_to_end
    assert_equal ['200'] * 5, together(5) { app.call('GET', '/v1/account', token).code }
    assert_equal 2, fake.to('/oauth/token').size
    assert_equal ['access-2'], fake.to('/v1/account').map(&:token).uniq
  end

  def test_a_renewal_goes_on_when_the_caller_is_stopped
    app, token = about_to_end
    session = app.people.sessions.find(TradersPost::Relay::Sessions.key(token))
    fake.hold = Thread::Queue.new
    asking = Thread.new { session.access_token }
    wait_until('the renewal') { fake.hold.num_waiting == 1 }
    asking.kill.join
    fake.hold << true
    assert_status 200, app.call('GET', '/v1/account', token)
    assert_equal 2, fake.to('/oauth/token').size
  end

  def test_nobody_is_signed_out_while_traderspost_is_down
    app, token = about_to_end
    fake.silent = true
    assert_status 503, app.call('GET', '/v1/account', token)
    assert_status 503, app.call('GET', '/hello', token)
    assert_empty fake.to('/v1/account')
    fake.silent = false
    assert_status 200, app.call('GET', '/v1/account', token)
  end

  def test_a_sign_in_ends_when_the_new_tokens_were_lost
    app, token = about_to_end
    fake.lost = true
    assert_status 503, app.call('GET', '/v1/account', token)
    fake.lost = false
    assert_status 401, app.call('GET', '/v1/account', token)
    assert_status 401, app.call('GET', '/hello', token)
    assert_equal 3, fake.to('/oauth/token').size
  end

  def test_a_call_can_be_too_large
    app = process
    token = app.sign_in
    assert_status 413, app.call('POST', '/v1/streaming/sessions', token, 'x' * ((1 << 20) + 1))
    assert_empty fake.to('/v1/streaming/sessions')
  end

  def test_a_refused_renewal_is_unauthorized
    ['/hello', '/v1/account'].each do |path|
      app, token = about_to_end
      fake.refresh_tokens.clear
      assert_status 401, app.call('GET', path, token)
      assert_empty fake.to('/v1/account')
    end
  end

  def test_a_refresh_token_that_was_not_spent_is_kept
    app, token = about_to_end
    fake.busy = true
    assert_status 503, app.call('GET', '/v1/account', token)
    fake.busy = false
    assert_status 200, app.call('GET', '/v1/account', token)
  end

  def test_what_traderspost_refuses_is_refused_here_too
    app = process
    token = app.sign_in
    fake.closed = true
    ['/hello', '/v1/account'].each do |path|
      answer = app.call('GET', path, token)
      assert_status 401, answer
      assert_equal 'application/problem+json', answer['content-type']
    end
  end

  def test_your_own_code_can_change_or_refuse_an_order
    after = []
    before = lambda do |change|
      raise TradersPost::Relay::Refused.new(403, 'not_this_one', 'This app does not trade it.') if change.body['GME']

      change.body = change.body.sub('100', '10')
    end
    app = process(allowed: [*ALLOWED, ORDERS], before: before, after: lambda { |change|
      after << [change.who.name, change.status, change.answer]
      raise 'your code is wrong'
    })
    token = app.sign_in
    refused = app.call('POST', '/v1/connection-accounts/a/orders', token, '{"symbol": "GME"}')
    assert_equal %w[403 not_this_one], [refused.code, JSON.parse(refused.body)['code']]
    order = '{"symbol": "AAPL", "quantity": "100"}'
    assert_status 201, app.call('POST', '/v1/connection-accounts/a/orders', token, order)
    assert_equal ['{"symbol": "AAPL", "quantity": "10"}'], fake.to('/v1/connection-accounts/a/orders').map(&:body)
    assert_equal [['Test account', 201, '{"order":{"id":"o1"}}']], after
  end

  private

  # A sign-in whose token is renewed at the next call.
  def about_to_end
    app = process
    fake.lasts = 30
    token = app.sign_in
    fake.lasts = 3600

    [app, token]
  end

  def together(count, &)
    Array.new(count) { Thread.new(&) }.map(&:value)
  end
end
