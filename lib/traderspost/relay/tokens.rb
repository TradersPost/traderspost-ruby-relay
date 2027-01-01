require_relative 'times'

module TradersPost
  module Relay
    # Those of TradersPost. They leave this server only to TradersPost, and into the store only encrypted.
    # @api private
    Tokens = Struct.new(:access, :refresh, :scopes, :ends, keyword_init: true) do
      # @param set [TradersPost::OAuth::TokenSet]
      def self.of(set)
        new(access: set.access_token, refresh: set.refresh_token, scopes: set.scopes, ends: set.expires_at&.to_f)
      end

      def expired?(now)
        !ends.nil? && ends - now <= Times::RENEW_BEFORE
      end

      def inspect
        '#<Tokens>'
      end
      alias_method :to_s, :inspect
    end
  end
end
