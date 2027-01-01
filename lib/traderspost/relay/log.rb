require 'logger'

module TradersPost
  module Relay
    # @api private
    module Log
      # On the error output, without a time, as a host adds one.
      def self.default
        Logger.new($stderr, formatter: ->(_, _, _, text) { "#{text}\n" })
      end

      # What and where. What an error says can have a token in it: some versions of Ruby print the objects it is about.
      def self.describe(error)
        "#{error.class}#{": #{error.message}" if error.is_a?(TradersPost::Error)} at #{error.backtrace&.first}"
      end

      # For your own code, which never gets a token.
      def self.tell(error)
        "#{error.class}: #{error.message} at #{error.backtrace&.first}"
      end
    end
  end
end
