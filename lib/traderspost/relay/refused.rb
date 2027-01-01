require 'json'

module TradersPost
  module Relay
    # An answer that says no. Raise it in `before` or in a call of your own: the client gets it as an error of
    # TradersPost.
    class Refused < StandardError
      attr_reader :status, :code

      def initialize(status, code, detail)
        super(detail)
        @status = status
        @code = code
      end

      # @api private
      def answer
        problem = { type: 'about:blank', title: message, status: status, code: code, detail: message }

        [status, { 'content-type' => 'application/problem+json' }, [JSON.generate(problem)]]
      end
    end

    # The sign-in is over.
    # @api private
    class SignInEnded < Refused
      def initialize
        super(401, 'unauthorized', 'The sign-in has ended. Sign in again.')
      end
    end

    # Not a 401, as the client would sign out. The call was not sent.
    # @api private
    class NotReady < Refused
      def initialize
        super(503, 'not_ready', 'Nothing was sent. Try again in a moment.')
      end
    end

    # This process has no room for one more.
    # @api private
    class Full < Refused
      def initialize
        super(503, 'full', 'The server is full. Try again in a moment.')
      end
    end

    # The store did not answer. `cause` has what it said.
    # @api private
    class StoreFailed < NotReady
      def reason
        cause ? "#{cause.class}: #{cause.message}" : 'it did not answer in time'
      end
    end
  end
end
