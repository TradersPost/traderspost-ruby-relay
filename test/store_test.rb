require_relative 'helper'

class StoreTest < RelayTest
  # It does not answer.
  class Broken < TradersPost::Relay::MemoryStore
    def get(_)
      raise 'gone'
    end
  end

  def setup
    super
    @store = TradersPost::Relay::MemoryStore.new
  end

  def test_a_sign_in_is_still_there_after_a_restart
    token = process(store: @store).sign_in
    again = process(store: @store)
    assert_status 200, again.call('GET', '/v1/account', token)
    again.sign_in
    assert_equal 1, fake.to('/oauth/register').size
    # With another secret nobody is signed in, and people can sign in again.
    other = process(store: @store, secret: 'x' * 32)
    assert_status 401, other.call('GET', '/v1/account', token)
    assert_status 200, other.call('GET', '/v1/account', other.sign_in)
  end

  def test_a_sign_in_can_begin_in_one_process_and_end_in_another
    one = process(store: @store)
    two = process(store: @store)
    state = AppProcess.query(one.ask)['state']
    back = two.call('GET', "/oauth/back?#{URI.encode_www_form(state: state, iss: fake.address, code: 'tp-code')}")
    code = AppProcess.query(back)['code']
    assert_status 200, one.take(code)
    assert_status 400, two.take(code)
  end

  def test_processes_share_one_renewal
    one = process(store: @store)
    two = process(store: @store)
    fake.lasts = 30
    token = one.sign_in
    fake.lasts = 3600
    calls = [one, two].cycle(3).map { |app| Thread.new { app.call('GET', '/v1/account', token).code } }
    assert_equal ['200'] * 6, calls.map(&:value)
    assert_equal 2, fake.to('/oauth/token').size
  end

  def test_signing_out_in_one_process_counts_in_the_other
    one = process(store: @store)
    two = process(store: @store, times: { check_every: 0.1 })
    token = one.sign_in
    phone = two.phone(token, 'market')
    one.sign_out(token)
    assert_equal 4403, phone.over # with no call of that device
    assert_status 401, two.call('GET', '/v1/account', token)
  end

  def test_nobody_is_signed_out_when_the_store_fails
    token = process(store: @store).sign_in
    broken = Broken.new
    broken.instance_variable_set(:@values, @store.instance_variable_get(:@values))
    assert_status 503, process(store: broken).call('GET', '/v1/account', token)
    assert_status 200, process(store: @store).call('GET', '/v1/account', token)
  end

  def test_the_store_never_gets_a_token_that_can_be_read
    app = process(store: @store)
    token = app.sign_in
    assert_status 200, app.call('GET', '/hello', token)
    values = @store.instance_variable_get(:@values)
    assert_operator values.size, :>=, 3
    values.each do |key, (value, _)|
      [token, 'access-', 'refresh-', 'Test account'].each { |secret| refute_includes "#{key} #{value}".b, secret }
    end
  end

  def test_a_value_only_opens_at_its_own_key_and_in_its_time
    vault = TradersPost::Relay::Vault.new(@store, SECRET, TradersPost::Relay::Times.new, Logger.new(nil))
    later = Time.now + 3600
    vault.save('session/one', { a: 'mine' }, later.to_f)
    assert_equal({ a: 'mine' }, vault.load('session/one'))
    @store.put('session/two', @store.get('session/one'), later)
    assert_nil vault.load('session/two')
    # Also when the store gives it for too long.
    vault.save('session/old', { a: 'mine' }, Time.now.to_f - 1)
    @store.put('session/old', @store.instance_variable_get(:@values)['session/old'].first, later)
    assert_nil vault.load('session/old')
  end

  def test_a_store_needs_a_long_secret
    assert_raises(ArgumentError) { process(store: @store, secret: 'short') }
  end

  def test_a_server_that_is_always_on_goes_on_after_a_restart
    heard = Thread::Queue.new
    shared = own_code { |event| heard << event }
    first = process(**shared)
    first.sign_in
    fake.socket('trading').asked('subscribe')
    # The second process waits while the first one runs the code, and takes over when that one ends.
    process(**shared, times: { claim_every: 0.05 })
    sleep 0.2
    assert_equal 1, fake.connections('trading').size
    stop(first)
    up = fake.socket('trading', 2)
    up.asked('subscribe')
    up.say(order('theirs-1'))
    assert_instance_of TradersPost::Stream::OrderUpdate, soon(heard)
    assert_equal 1, fake.to('/v1/account').size
  end

  def test_another_process_waits_for_code_that_is_slow_to_stop
    started = Thread::Queue.new
    go_on = Thread::Queue.new
    run = lambda do |name|
      process(**own_code, times: { claim_lasts: 0.3, claim_every: 0.05 }, start: lambda { |_|
        started << name
        go_on.pop if name == :one
      })
    end
    one = run.call(:one)
    one.sign_in
    assert_equal :one, soon(started)
    run.call(:two) # which finds the person in the store
    stopping = Thread.new { stop(one) }
    assert_nil soon(started, 0.8), 'Both run at the same time.'
    go_on << true
    assert_equal :two, soon(started)
    stopping.join
  end

  def test_your_own_code_hears_that_it_must_stop
    stopped = Thread::Queue.new
    app = process(**own_code { |_, stop| stopped << stop.sleep(30) })
    app.sign_in
    fake.socket('trading').asked('subscribe')
    fake.socket('trading').say(order('theirs-1'))
    sleep 0.1
    stop(app)
    assert_equal false, soon(stopped)
  end

  def test_a_client_can_use_any_process
    one = process(store: @store)
    two = process(store: @store)
    token = one.sign_in
    phone = Phone.to(two, 'market', one.endpoints(token)['market']['ticket'])
    assert_equal 'hello', phone.next['type']
    phone.subscribe(channels: ['quotes'], symbols: ['AAPL'])
    assert_equal 1, fake.connections('market').size
  end

  private

  def own_code(&heard)
    { store: @store, always_on: true, start: ->(who) { who.subscribe(:trading) },
      happened: ->(_, event, stop) { heard&.call(event, stop) } }
  end
end
