# The server of an app: the app signs in and trades through it, and it hears what happens to their orders.
# Start it with `bundle exec ruby example/server.rb`.

require 'traderspost/relay'

server = TradersPost::Relay::Server.new(
  name: 'Example app',
  api: 'https://api.traderspost.io',
  address: 'http://localhost:8010',
  client_addresses: ['http://localhost/'],
  allowed: [
    ['GET', %r{/v1/(account|connections|connection-accounts)}],
    ['POST', %r{/v1/streaming/sessions}]
  ],
  scopes: [TradersPost::Scope::READ_ACCOUNT, TradersPost::Scope::READ_TRADING, TradersPost::Scope::STREAM_TRADING],
  # Your own code. It runs while the app is open, or with always_on for as long as somebody is signed in.
  start: ->(who) { who.subscribe(:trading) },
  happened: lambda { |who, event, _stop|
    warn "An order of #{who.name}: #{event.event}" if event.is_a?(TradersPost::Stream::OrderUpdate)
  }
)
server.listen('127.0.0.1', 8010) { warn 'The server runs at http://localhost:8010' }
