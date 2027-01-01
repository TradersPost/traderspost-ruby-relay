require_relative 'helper'

class LiveTest < RelayTest
  QUOTES = { channels: ['quotes'], symbols: ['AAPL'] }.freeze

  def test_devices_share_one_connection_and_each_gets_only_its_own
    app = process
    one = app.phone(app.sign_in, 'market')
    two = app.phone(app.sign_in, 'market')
    first = one.subscribe(QUOTES)
    second = two.subscribe(QUOTES.merge(symbols: ['MSFT']))
    up = fake.socket('market')
    assert_equal [['AAPL'], ['MSFT']], [up.asked('subscribe')['symbols'], up.asked('subscribe')['symbols']]
    up.say(type: 'quote', subscriptions: ['theirs-2'], data: 'msft')
    up.say(type: 'quote', subscriptions: ['theirs-1'], data: 'aapl')
    up.say(type: 'quote', subscriptions: %w[theirs-1 theirs-2], data: 'both')
    [[one, 'aapl', first], [one, 'both', first], [two, 'msft', second], [two, 'both', second]].each do |phone, data, id|
      assert_equal [data, [id]], phone.next.values_at('data', 'subscriptions')
    end
    assert_equal 1, fake.connections('market').size
  end

  def test_what_this_server_does_not_know_goes_on_as_it_came
    app = process
    one = app.phone(app.sign_in, 'market')
    id = one.subscribe(QUOTES)
    fake.socket('market').say(type: 'invented', subscriptions: ['theirs-1'], more: [1.50, nil, { a: 'b' }])
    assert_equal({ 'type' => 'invented', 'subscriptions' => [id], 'more' => [1.5, nil, { 'a' => 'b' }] }, one.next)
  end

  def test_numbers_have_no_gaps_for_a_device
    app = process
    one = app.phone(app.sign_in, 'trading')
    two = app.phone(app.sign_in, 'trading')
    [one, two].each { |phone| phone.subscribe(channels: ['orders']) }
    %w[theirs-1 theirs-2 theirs-1].each { |id| fake.socket('trading').say(order(id)) }
    assert_equal [1, 2, 1], [one.next['seq'], one.next['seq'], two.next['seq']]
  end

  def test_a_resync_brings_a_snapshot_to_that_device_alone
    app = process
    one = app.phone(app.sign_in, 'trading')
    id = one.subscribe(channels: ['orders'])
    up = fake.socket('trading')
    up.asked('subscribe')
    one.say(op: 'resync', id: 'r', subscription_id: id)
    up.asked('subscribe')
    snapshot = { type: 'snapshot', subscriptions: ['theirs-2'], context: { connection_account_id: 'a' },
                 channel: 'orders', reason: 'subscribe', seq: 9, part: 1, parts: 1, data: { orders: [] } }
    up.say(snapshot)
    assert_equal ['client_requested', [id]], one.next.values_at('reason', 'subscriptions')
    up.say(snapshot.merge(reason: 'reconnected'))
    assert_equal 'reconnected', one.next['reason']
    one.say(op: 'resync', id: 'r2', subscription_id: id)
    assert_equal 'rate_limited', one.next['code']
  end

  def test_a_refused_subscription_is_told_and_the_connection_stays
    app = process
    one = app.phone(app.sign_in, 'market')
    one.say(op: 'subscribe', id: 'mine', **QUOTES, symbols: ['NONE'])
    assert_equal %w[error mine invalid_symbols], one.next.values_at('type', 'id', 'code')
    one.say(op: 'subscribe', id: 'mine', channels: ['quotes'])
    assert_equal %w[error mine validation_failed], one.next.values_at('type', 'id', 'code')
    one.subscribe(QUOTES)
    assert_equal 1, fake.connections('market').size
  end

  def test_a_device_can_ping_and_unsubscribe
    app = process
    one = app.phone(app.sign_in, 'market')
    id = one.subscribe(QUOTES)
    one.say(op: 'ping', id: 'p')
    assert_equal %w[pong p], one.next.values_at('type', 'id')
    one.say(op: 'unsubscribe', id: 'u', subscription_id: id)
    assert_equal ['unsubscribed', 'u', id], one.next.values_at('type', 'id', 'subscription_id')
    assert_equal 'theirs-1', fake.socket('market').asked('unsubscribe')['subscription_id']
    one.say(op: 'invented', id: 'i')
    assert_equal 'invalid_command', one.next['code']
    one.say([1])
    assert_equal 4400, one.over
  end

  def test_your_own_code_hears_with_no_device_connected
    app = process(**own_code(heard = Thread::Queue.new))
    app.sign_in
    { 'trading' => 'order', 'market' => 'quote' }.each do |endpoint, kind|
      up = fake.socket(endpoint)
      up.asked('subscribe')
      up.say(order('theirs-1').merge(type: kind))
    end
    got = [soon(heard), soon(heard)].map { |event| event.class.name.split('::').last }
    assert_equal %w[OrderUpdate Quote], got.sort
  end

  def test_an_error_in_your_own_code_does_not_stop_the_server
    app = process(**own_code(nil))
    one = app.phone(app.sign_in, 'trading')
    fake.socket('trading').asked('subscribe')
    fake.socket('trading').say(order('theirs-1'))
    one.subscribe(channels: ['orders'])
    fake.socket('trading').say(order('theirs-2'))
    assert_equal 'order', one.next['type']
    wait_until('the log') { app.log.string.include?('Your own code failed') }
  end

  def test_a_lost_connection_disconnects_the_devices_and_comes_back
    app = process(**own_code(heard = Thread::Queue.new))
    token = app.sign_in
    one = app.phone(token, 'trading')
    fake.socket('trading').cut
    assert_equal 4503, one.over
    assert_equal({ 'type' => 'goodbye', 'reason' => 'going_away', 'reconnect_after_ms' => 1000 }, one.next.except('ts'))
    # It comes back, and so does what your own code asked for.
    again = app.phone(token, 'trading')
    fake.socket('trading', 2).asked('subscribe')
    again.subscribe(channels: ['orders'])
    fake.socket('trading', 2).say(order('theirs-1'))
    assert_instance_of TradersPost::Stream::OrderUpdate, soon(heard)
  end

  def test_signing_out_ends_the_live_data_of_that_device_alone
    app = process
    leaves = app.sign_in
    one = app.phone(leaves, 'market')
    two = app.phone(app.sign_in, 'market')
    two.subscribe(QUOTES)
    waiting = app.endpoints(leaves)['market']['ticket']
    app.sign_out(leaves)
    assert_equal 4403, one.over
    assert_empty Phone.to(app, 'market', waiting).tap(&:over).heard
    fake.socket('market').say(type: 'quote', subscriptions: ['theirs-1'])
    assert_equal 'quote', two.next['type']
  end

  def test_the_others_go_on_with_a_token_that_still_works
    app = process
    app.sign_in
    stays = app.sign_in
    app.phone(app.sign_in, 'market')
    two = app.phone(stays, 'market')
    up = fake.socket('market')
    fake.refused[up.token] = true
    up.close(4403, 'access_removed')
    assert_equal 4503, two.over
    app.phone(stays, 'market').subscribe(QUOTES)
    refute_equal up.token, fake.socket('market', 2).token
  end

  def test_a_ticket_opens_one_connection_to_its_own_endpoint
    app = process
    endpoints = app.endpoints(app.sign_in)
    assert_empty Phone.to(app, 'trading', endpoints['market']['ticket']).tap(&:over).heard
    assert_equal 'hello', Phone.to(app, 'trading', endpoints['trading']['ticket']).next['type']
    assert_empty Phone.to(app, 'trading', endpoints['trading']['ticket']).tap(&:over).heard
  end

  def test_a_refused_connection_is_closed
    at = URI(process.address)
    socket = TCPSocket.new(at.host, at.port)
    socket.write("GET /stream/market HTTP/1.1\r\nHost: here\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
    assert_match(/ 401 /, Timeout.timeout(5) { socket.read })
  end

  def test_a_device_goes_on_with_a_ticket_of_its_own
    app = process
    mine = app.sign_in
    one = app.phone(mine, 'market')
    one.say(op: 'reauthorize', id: 'r', ticket: app.endpoints(app.sign_in)['market']['ticket'])
    assert_equal %w[error r], one.next.values_at('type', 'id')
    one.say(op: 'reauthorize', id: 'r', ticket: app.endpoints(mine)['market']['ticket'])
    assert_equal %w[reauthorized r], one.next.values_at('type', 'id')
  end

  def test_the_client_never_gets_a_ticket_or_an_address_of_traderspost
    app = process
    got = app.call('POST', '/v1/streaming/sessions', app.sign_in, '{}').body
    refute_includes got, 'access-'
    refute_includes got, fake.address.delete_prefix('http://')
    assert_includes got, '"extra":1'
  end

  def test_a_device_that_does_not_read_is_dropped
    app = process
    slow = app.phone(app.sign_in, 'market')
    fast = app.phone(app.sign_in, 'market')
    [slow, fast].each { |phone| phone.subscribe(QUOTES) }
    slow.instance_variable_get(:@thread).kill # it stays connected
    up = fake.socket('market')
    message = { type: 'quote', subscriptions: %w[theirs-1 theirs-2], data: 'x' * 10_000 }
    3000.times do |i|
      up.say(message)
      fast.next if i >= 50
    end
    wait_until('only one is left') { app.people.sockets.size == 1 }
    50.times { fast.next }
  end

  def test_it_sleeps_when_no_client_is_connected
    heard = Thread::Queue.new
    app = process(**own_code(heard), always_on: false, times: { linger: 0.02 })
    token = app.sign_in
    app.call('GET', '/v1/account', token)
    sleep 0.05
    assert_empty fake.connections('market') + fake.connections('trading')
    [1, 2].each do |round|
      # A client wakes it, with your own code, and nobody signs in again.
      one = app.phone(token, 'market')
      up = fake.socket('trading', round)
      up.asked('subscribe')
      up.say(order('theirs-1'))
      assert_instance_of TradersPost::Stream::OrderUpdate, soon(heard)
      one.cut
      %w[market trading].each { |endpoint| fake.socket(endpoint, round).over }
    end
    assert_equal 1, fake.to('/oauth/token').size
  end

  def test_a_server_that_is_full_refuses_who_is_new_and_the_others_go_on
    app = process
    stays = app.sign_in
    one = app.phone(stays, 'market')
    room = app.people.room
    room.define_singleton_method(:for_people?) { false }
    assert_empty Phone.to(app, 'trading', app.endpoints(stays)['trading']['ticket']).tap(&:over).heard
    app.phone(app.sign_in, 'market') # it shares the connection that is there
    one.subscribe(QUOTES)
    room.define_singleton_method(:for_devices?) { |_| false }
    assert_empty Phone.to(app, 'market', app.endpoints(stays)['market']['ticket']).tap(&:over).heard
    assert_operator TradersPost::Relay::Room.new(300).instance_variable_get(:@threads), :<, 300
  end

  def test_a_client_that_comes_back_soon_finds_the_same_connection
    app = process
    token = app.sign_in
    app.phone(token, 'market').close
    app.phone(token, 'market').subscribe(QUOTES)
    assert_equal 1, fake.connections('market').size
  end

  def test_subscribing_outside_your_own_code_does_nothing
    app = process
    token = app.sign_in
    app.relay.handle('GET /subscribe') do |_, who|
      who.subscribe(:trading)
      TradersPost::Relay.json({})
    end
    assert_status 200, app.call('GET', '/subscribe', token)
    assert_empty fake.connections('trading')
    assert_includes app.log.string, 'Nothing was subscribed'
  end

  private

  def own_code(heard)
    { always_on: true,
      start: lambda { |who|
        who.subscribe(:trading)
        who.subscribe(:market, %w[AAPL])
      },
      happened: lambda { |_, event, _|
        raise 'your code is wrong' unless heard

        heard << event
      } }
  end
end
