class BotGuard
  module Proof
    MAX_AGE = 600
    NONCE = /\A\d{1,12}\z/
    CHALLENGE = /\A(\d{1,12})\.(\h{32})\z/

    def self.challenge(visitor_id, now)
      ts = now.to_i
      "#{ts}.#{mac(visitor_id, ts)}"
    end

    def self.valid?(visitor_id:, challenge:, nonce:, bits:, now:)
      return false unless nonce.is_a?(String) && NONCE.match?(nonce)

      match = CHALLENGE.match(challenge) if challenge.is_a?(String)
      return false unless match

      ts = match[1].to_i
      age = now.to_i - ts
      return false if age.negative? || age > MAX_AGE
      return false unless ActiveSupport::SecurityUtils.secure_compare(match[2], mac(visitor_id, ts))

      leading_zero_bits(Digest::SHA256.digest("#{challenge}.#{nonce}")) >= bits
    end

    def self.leading_zero_bits(bytes)
      count = 0
      bytes.each_byte do |b|
        return count + 8 - b.bit_length if b != 0

        count += 8
      end
      count
    end

    def self.mac(visitor_id, ts)
      OpenSSL::HMAC.hexdigest("SHA256", key, "#{visitor_id}.#{ts}")[0, 32]
    end

    def self.key
      @key ||= Rails.application.key_generator.generate_key("bot_guard pow", 32)
    end
  end
end
