require_relative 'log'
require_relative 'refused'

module TradersPost
  module Relay
    # A call of the client that changes something.
    class Change
      # @return [Person]
      attr_reader :who
      attr_reader :method, :path
      # What is sent: `before` may change it.
      attr_accessor :body
      # What TradersPost answered, for `after`.
      attr_accessor :status, :answer

      # @api private
      def initialize(who, method, path, body)
        @who = who
        @method = method
        @path = path
        @body = body
      end
    end

    # Passes the allowed calls on to TradersPost.
    # @api private
    class Calls
      LARGEST = 1 << 20
      # A . or .. as a part of a path, also between encoded slashes, and %2e, which stands for a dot. They lead to
      # another path, whatever the patterns of the app say.
      ELSEWHERE = %r{%2e|(?:\A|[/\\]|%2f|%5c)\.\.?(?:\z|[/\\]|%2f|%5c)}i
      SENT_ON = { 'accept' => 'HTTP_ACCEPT', 'content-type' => 'CONTENT_TYPE',
                  'idempotency-key' => 'HTTP_IDEMPOTENCY_KEY' }.freeze
      SENT_BACK = %w[content-type retry-after x-request-id].freeze

      def initialize(people, tickets, allowed:, before:, after:)
        @people = people
        @tickets = tickets
        @allowed = allowed.map { |method, path| [method, /\A(?:#{path})\z/] }
        @before = before
        @after = after
      end

      def pass_on(request)
        session = @people.sessions.of(request)
        method = request.request_method
        path = request.path_info
        unless allowed?(method, path)
          raise Refused.new(403, 'not_allowed_here', 'The server of this app does not pass on this call.')
        end

        body = body_of(request)
        # Opening live data changes nothing, and is not for your own code.
        opening = method == 'POST' && path == '/v1/streaming/sessions'
        change = about_to_change(session, method, path, body) unless method == 'GET' || opening
        answer = send_on(request, session, change ? change.body : body)
        return @tickets.give(session, answer.body) if opening && answer.code == '201'

        changed(change, answer) if change

        [answer.code.to_i, SENT_BACK.filter_map do |name|
          [name, answer[name]] if answer[name]
        end.to_h, [answer.body.to_s]]
      end

      private

      # `path` is as the call came.
      def allowed?(method, path)
        !path.match?(ELSEWHERE) && @allowed.any? { |allowed, pattern| method == allowed && path.match?(pattern) }
      end

      def body_of(request)
        body = request.body&.read(LARGEST + 1).to_s
        raise Refused.new(413, 'too_large', 'The call is too large.') if body.bytesize > LARGEST

        body
      end

      def about_to_change(session, method, path, body)
        return unless @before || @after

        change = Change.new(@people.joined(session).person, method, path, body)
        @before&.call(change)

        change
      end

      def send_on(request, session, body)
        headers = SENT_ON.filter_map { |name, key| [name, request.get_header(key)] if request.get_header(key) }.to_h
        query = request.query_string.empty? ? '' : "?#{request.query_string}"
        headers['authorization'] = "Bearer #{session.access_token}"

        @people.api.send_once(request.request_method, "#{request.path_info}#{query}", headers, body)
      end

      def changed(change, answer)
        change.status = answer.code.to_i
        change.answer = answer.body.to_s
        @after&.call(change)
      rescue StandardError, ScriptError => e
        # The call was made: the client must hear what came of it.
        @people.log.error("Your own code failed: #{Log.tell(e)}")
      end
    end
  end
end
