# frozen_string_literal: true

module ListMail
  # Written by the rspamd rule list_mark.lua, both sides have to agree on the format.
  class Mark
    HEADER = "X-Hackorum-List-Mark"
    FORMAT = /\Av1; from=([^\s;]+); dkim=([^\s;]*); mac=(\h{64})\z/

    attr_reader :envelope_sender, :dkim_domains

    def self.find(headers, message_id:, keys:)
      return if !message_id.is_a?(String) || message_id.empty? || message_id == "undef"

      headers.each do |header|
        from, dkim, mac = FORMAT.match(header.squish)&.captures
        next unless mac
        next unless keys.any? { |key| ActiveSupport::SecurityUtils.secure_compare(sign(key, from, dkim, message_id), mac) }

        return new(envelope_sender: from, dkim_domains: dkim.split(","))
      end
      nil
    end

    def self.sign(key, from, dkim, message_id)
      OpenSSL::HMAC.hexdigest("SHA256", key, [ "v1", from, dkim, message_id ].join("\n"))
    end

    def initialize(envelope_sender:, dkim_domains:)
      @envelope_sender = envelope_sender
      @dkim_domains = dkim_domains
    end
  end
end
