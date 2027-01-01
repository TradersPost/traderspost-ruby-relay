module TradersPost
  module Relay
    # A TradersPost account that is signed in, with the permissions it gave, on one or more devices.
    class Person
      attr_reader :account_id, :name
      # The SDK for this person, for your own calls.
      # @return [TradersPost::Client]
      attr_reader :client

      # @api private
      def initialize(account_id:, name:, client:, &subscribe)
        @account_id = account_id
        @name = name
        @client = client
        @subscribe = subscribe
      end

      # Gets your own code live data, which `happened` is told. Call it in `start`, or later while your own code runs.
      # `endpoint` and `spec` are those of `TradersPost::Stream#subscribe`.
      #
      #   who.subscribe(:trading)
      #   who.subscribe(:market, %w[AAPL MSFT])
      def subscribe(endpoint, spec = true)
        @subscribe.call(endpoint.to_sym, spec)
      end

      def inspect
        "#<#{self.class.name} #{account_id}>"
      end
    end
  end
end
