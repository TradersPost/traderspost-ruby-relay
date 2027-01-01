require 'json'
require 'openssl'
require 'securerandom'
require_relative 'memory_store'
require_relative 'refused'
require_relative 'times'

module TradersPost
  module Relay
    # Encrypts what goes into the store, with AES-256-GCM. The key of a value is sealed with it, so nobody who can
    # write to the store can put the sign-in of one person in the place of another.
    # @api private
    class Vault
      CIPHER = 'aes-256-gcm'.freeze
      SHORTEST_SECRET = 32
      NONCE = 12
      TAG = 16

      def initialize(store, secret, times, log)
        secret = SecureRandom.hex(32) if store.nil?
        if secret.to_s.bytesize < SHORTEST_SECRET
          raise ArgumentError,
                'A store needs a secret of 32 characters or more, such as what `openssl rand -hex 32` prints.'
        end

        @store = store || MemoryStore.new
        @key = OpenSSL::KDF.hkdf(secret, salt: '', info: 'traderspost ruby relay store', length: 32, hash: 'SHA256')
        @times = times
        @log = log
      end

      # `value` is a Hash, and `ends` the seconds of a time.
      def save(key, value, ends)
        # When it ends is sealed too, for a store that gives a value for too long.
        sealed = seal(key, [ends.to_i].pack('Q>') + JSON.generate(value))
        ask { @store.put(key, sealed, Time.at(ends.to_i)) }
      end

      # A Hash, or nil when there is none. One that was sealed with another secret counts as none, so that people sign
      # in again.
      def load(key)
        sealed = ask { @store.get(key) }
        return if sealed.nil? || sealed.empty?

        plain = unseal(key, sealed)
        unless plain
          @log.warn('Something in the store was saved with another secret, and is left out.')
          return
        end

        return if plain.unpack1('Q>') <= @times.now

        JSON.parse(plain.byteslice(8..).force_encoding('UTF-8'), symbolize_names: true)
      end

      # Loads a value that works once.
      def take(key)
        value = load(key)

        value if value && delete(key)
      end

      def delete(key)
        ask { @store.delete(key) }
      end

      # For what is over anyway.
      def forget(key)
        delete(key)
      rescue StoreFailed => e
        @log.warn("A sign-in that is over is still in the store: #{e.reason}")
      end

      def keys(prefix)
        ask { @store.keys(prefix) }
      end

      def claim(key, holder, seconds)
        ask { @store.claim(key, holder, seconds) }
      end

      def give_back(key, holder)
        claim(key, holder, 0)
      rescue StoreFailed => e
        @log.warn("A claim was not given back, and runs out by itself: #{e.reason}")
      end

      # Does something while this process has the key for itself, and waits for that first.
      def alone(key, seconds)
        holder = SecureRandom.hex(16)
        till = @times.steady + (2 * seconds)
        until claim(key, holder, seconds)
          raise StoreFailed if @times.steady > till

          sleep(0.2)
        end

        begin
          yield
        ensure
          give_back(key, holder)
        end
      end

      private

      def seal(key, plain)
        cipher = OpenSSL::Cipher.new(CIPHER).encrypt
        cipher.key = @key
        nonce = cipher.random_iv
        cipher.auth_data = key

        nonce + cipher.update(plain) + cipher.final + cipher.auth_tag(TAG)
      end

      def unseal(key, sealed)
        return if sealed.bytesize < NONCE + 8 + TAG

        cipher = OpenSSL::Cipher.new(CIPHER).decrypt
        cipher.key = @key
        cipher.iv = sealed.byteslice(0, NONCE)
        cipher.auth_tag = sealed.byteslice(-TAG, TAG)
        cipher.auth_data = key

        cipher.update(sealed.byteslice(NONCE...-TAG)) + cipher.final
      rescue OpenSSL::Cipher::CipherError
        nil
      end

      # On a thread of its own, so that a store that hangs holds up nobody for longer, and a question is never cut off
      # in the middle.
      def ask(&question)
        asking = Thread.new do
          Thread.current.report_on_exception = false
          question.call
        end
        raise StoreFailed unless asking.join(Times::STORE)

        asking.value
      rescue StoreFailed
        raise
      rescue StandardError
        raise StoreFailed
      end
    end
  end
end
