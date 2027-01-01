require_relative 'lib/traderspost/relay/version'

Gem::Specification.new do |s|
  s.name = 'traderspost-relay'
  s.version = TradersPost::Relay::VERSION
  s.authors = ['TradersPost']
  s.email = ['support@traderspost.io']
  s.homepage = 'https://github.com/TradersPost/traderspost-ruby-relay'
  s.summary = 'For the server of a trading app on TradersPost'
  s.description = 'Stands between a trading app and TradersPost: sign-in, calls, live data and your own code.'
  s.license = 'Apache-2.0'
  s.required_ruby_version = '>= 3.1'
  s.metadata = { 'homepage_uri' => s.homepage, 'rubygems_mfa_required' => 'true' }

  s.add_dependency 'logger', '>= 1.4.1', '< 3'
  s.add_dependency 'nio4r', '~> 2.7'
  s.add_dependency 'puma', '>= 7', '< 9'
  s.add_dependency 'rack', '~> 3.1'
  s.add_dependency 'traderspost', '~> 0.7.0'
  s.add_dependency 'websocket-driver', '~> 0.7', '>= 0.7.7'

  s.files = Dir['lib/**/*.rb'] + %w[LICENSE README.md]
  s.require_paths = ['lib']
end
