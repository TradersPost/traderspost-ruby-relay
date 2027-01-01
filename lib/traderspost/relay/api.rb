require 'net/http'
require 'traderspost'
require_relative 'refused'
require_relative 'times'

module TradersPost
  module Relay
    # The way to TradersPost. Nothing is sent twice.
    # @api private
    class Api
      # An app that TradersPost knows: this server. Tokens are only renewed by the app they were given to.
      App = Struct.new(:client_id, :issuer, :authorize, :token, :revoke, :ends, keyword_init: true)

      attr_reader :address

      def initialize(address)
        @address = address.chomp('/')
        @at = URI(@address)
      end

      # The SDK. The block gives the token for each call.
      def client(&token)
        Client.new(token_provider: token, base_url: @address, timeout: Times::CALL)
      end

      def oauth(app = nil)
        return OAuth.new(base_url: @address, timeout: Times::CALL) unless app

        OAuth.new(client_id: app.client_id, base_url: @address, timeout: Times::CALL,
                  authorization_endpoint: app.authorize,
                  token_endpoint: app.token, revocation_endpoint: app.revoke)
      end

      # Makes this server known to TradersPost.
      def register(name, back, ends)
        about = oauth.discover
        client = oauth.with_metadata(about).register(name: name, redirect_uris: [back])

        App.new(client_id: client.client_id, issuer: about.issuer, authorize: about.authorization_endpoint,
                token: about.token_endpoint, revoke: about.revocation_endpoint, ends: ends)
      end

      # Sends a call, once. It is never repeated: an order without an answer may have reached the broker. So each has a
      # connection of its own: one that was kept can turn out to be closed when the call is under way.
      # @return [Net::HTTPResponse] it was read to the end. Redirects are not followed.
      def send_once(method, target, headers, body)
        http = Net::HTTP.new(@at.host, @at.port)
        http.use_ssl = @at.scheme == 'https'
        http.open_timeout = http.read_timeout = http.write_timeout = Times::CALL
        http.max_retries = 0 # without this it sends a GET again when there is no answer
        http.ignore_eof = false # an answer that was cut short is no answer
        http.request(request(method, target, headers, body))
      rescue StandardError
        raise Refused.new(504, 'no_answer',
                          'TradersPost did not answer. The call may have arrived: look before you repeat it.')
      end

      private

      def request(method, target, headers, body)
        has_body = method != 'GET'
        call = Net::HTTPGenericRequest.new(method, has_body, method != 'HEAD', "#{@at.path}#{target}")
        headers.each { |name, value| call[name] = value }
        if has_body
          call.body = body
          call['content-type'] ||= 'application/json' # an older Ruby would call it a form
        end

        call
      end
    end
  end
end
