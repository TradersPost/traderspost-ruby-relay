require 'traderspost'
require_relative 'relay/version'
require_relative 'relay/refused'
require_relative 'relay/memory_store'
require_relative 'relay/server'

module TradersPost
  # What stands between the client of an app and TradersPost, in the server of that app. {Server} is where it starts.
  #
  # To the client it looks like TradersPost, so the client uses the TradersPost SDK as always, with another address. The
  # sign-in, the calls and the live data all go through it, and code of yours can stand in the way of a call, hear what
  # happens and act on it, also when no client is there.
  module Relay
    # An answer of a call of your own, as JSON.
    def self.json(body, status = 200, headers = {})
      [status, { 'content-type' => 'application/json' }.merge(headers), [JSON.generate(body)]]
    end
  end
end
