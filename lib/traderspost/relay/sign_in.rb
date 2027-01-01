require 'rack'
require 'securerandom'
require 'uri'
require_relative 'api'
require_relative 'refused'
require_relative 'sessions'
require_relative 'tokens'

module TradersPost
  module Relay
    # The sign-in, as the client sees it: the same as that of TradersPost. But the tokens of TradersPost stay here. The
    # client gets a token of this server, which opens nothing else. It is sent in a header and never in a cookie, so no
    # other page can use it and there is nothing to forge.
    # @api private
    class SignIn
      # The block is called with each new sign-in.
      def initialize(api, vault, sessions, times, log, name:, address:, client_addresses:, scopes:, &came)
        @api = api
        @vault = vault
        @sessions = sessions
        @log = log
        @times = times
        @name = name
        @address = address
        @back = "#{address}/oauth/back"
        # The only addresses a sign-in goes back to: a scheme of the app or a page.
        @client_addresses = client_addresses.map { |one| without_port(one) }
        @scopes = scopes
        @came = came
        @registering = Mutex.new
      end

      def about(_request)
        at = "#{@address}/oauth"

        Relay.json({
                     issuer: @address,
                     authorization_endpoint: "#{at}/authorize",
                     token_endpoint: "#{at}/token",
                     registration_endpoint: "#{at}/register",
                     revocation_endpoint: "#{at}/revoke",
                     response_types_supported: ['code'],
                     grant_types_supported: ['authorization_code'],
                     code_challenge_methods_supported: ['S256'],
                     token_endpoint_auth_methods_supported: ['none'],
                     authorization_response_iss_parameter_supported: true
                   })
      end

      # There is one client, this app's own.
      def register(_request)
        Relay.json({ client_id: 'client', token_endpoint_auth_method: 'none' }, 201)
      end

      # Sends the person on to TradersPost. The client proves with its challenge that it is the one that asked.
      def authorize(request)
        asked = fields(request.query_string)
        unless @client_addresses.include?(without_port(asked['redirect_uri'].to_s))
          raise Refused.new(400, 'invalid_request', 'This address is not one of the client of this app.')
        end
        if asked['code_challenge_method'] != 'S256' || asked['code_challenge'].to_s.empty?
          raise Refused.new(400, 'invalid_request', 'A sign-in needs a code challenge.')
        end

        app = registration
        ours = @api.oauth(app).new_authorization_request(redirect_uri: @back, scopes: granted(asked['scope']))
        # In the store, as this server can fall asleep or the person can come back to another process.
        @vault.save("signin/#{Sessions.key(ours.state)}",
                    { address: asked['redirect_uri'], client_state: asked['state'].to_s,
                      challenge: asked['code_challenge'],
                      app: app.to_h, state: ours.state, verifier: ours.code_verifier }, @times.now + Times::SIGN_IN)

        redirect(ours.url)
      end

      # TradersPost sends the person here. The tokens stay, and the client gets a code of this server.
      def back(request)
        one = @vault.take("signin/#{Sessions.key(fields(request.query_string)['state'])}")
        raise Refused.new(400, 'invalid_request', 'This sign-in is over. Start it again.') unless one

        answer = { state: one[:client_state], iss: @address }.merge(exchange(one, request.query_string))

        redirect("#{one[:address]}#{one[:address].include?('?') ? '&' : '?'}#{URI.encode_www_form(answer)}")
      end

      # Takes the code, once, for a token of this server.
      def token(request)
        sent = fields(request.body&.read)
        one = @vault.take("code/#{Sessions.key(sent['code'])}")
        return Relay.json({ error: 'invalid_grant' }, 400) unless one && asked_by?(one, sent)

        token = SecureRandom.urlsafe_base64(32)
        scopes = one[:tokens][:scopes]
        saved = { app: one[:app], tokens: one[:tokens], scopes: scopes, ends: @times.now + Times::SESSION }
        @came.call(@sessions.add(token, saved))

        Relay.json({ access_token: token, token_type: 'Bearer', expires_in: Times::SESSION, scope: scopes.join(' ') },
                   200, 'cache-control' => 'no-store')
      end

      # Signs out: here, and at TradersPost.
      def revoke(request)
        session = @sessions.find(Sessions.key(fields(request.body&.read)['token']))
        session&.revoke { @sessions.forget(session) }

        [200, {}, []]
      end

      private

      def exchange(one, query)
        app = Api::App.new(**one[:app])
        code = OAuth.parse_callback("#{@back}?#{query}", state: one[:state], issuer: app.issuer)
        tokens = @api.oauth(app).exchange(code: code, redirect_uri: @back, code_verifier: one[:verifier])
        ours = SecureRandom.urlsafe_base64(32)
        @vault.save("code/#{Sessions.key(ours)}", one.merge(tokens: Tokens.of(tokens).to_h), @times.now + Times::SIGN_IN)
        app.ends = @times.now + Times::REGISTERED
        @vault.save(registered_at, app.to_h, app.ends)

        { code: ours }
      rescue TradersPost::Error => e # it said no, or did not answer
        said = e.code == 'access_denied' ? 'access_denied' : 'server_error'
        @log.warn("Somebody could not sign in: #{e.message}") if said == 'server_error'
        { error: said }
      end

      def asked_by?(one, sent)
        sent['redirect_uri'] == one[:address] &&
          Rack::Utils.secure_compare(OAuth.code_challenge(sent['code_verifier']), one[:challenge])
      end

      # Makes this server known to TradersPost, at the first sign-in.
      def registration
        @registering.synchronize do
          known = @vault.load(registered_at)
          next Api::App.new(**known) if known

          app = @api.register(@name, @back, @times.now + Times::REGISTERED)
          @vault.save(registered_at, app.to_h, app.ends)
          app
        end
      end

      # Where the store has this server as an app. It is another app when its address changes.
      def registered_at
        "app/#{Sessions.key("#{@api.address} #{@address} #{@name}")}"
      end

      def granted(asked)
        scopes = @scopes & asked.to_s.split

        scopes.empty? ? [Scope::READ_ACCOUNT] : scopes
      end

      # On this computer the port can change, so it does not count there.
      def without_port(address)
        here = address.match(%r{\A(http://(?:localhost|127\.0\.0\.1))(?::[0-9]+)?/?\z})

        here ? "#{here[1]}/" : address
      end

      # The first of each, as the SDK reads them.
      def fields(form)
        URI.decode_www_form(form.to_s).reverse.to_h
      rescue ArgumentError
        raise Refused.new(400, 'invalid_request', 'This is not a form.')
      end

      def redirect(address)
        [302, { 'location' => address }, []]
      end
    end
  end
end
