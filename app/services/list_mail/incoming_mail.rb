# frozen_string_literal: true

module ListMail
  class IncomingMail
    attr_reader :raw, :mail

    def initialize(raw)
      @raw = raw
      @mail = Mail.new(raw)
    end

    # Mail makes up a new id for an empty header each time it reads one.
    # Ask its own field, it does not read every line of a very long header.
    def message_id
      mail.message_id if mail.header[:message_id]&.unparsed_value.present?
    end

    def within_send_window?(sent_at)
      dates = headers("Date")
      return false unless dates.one?

      parsed = Date._rfc2822(dates.first.gsub(/\([^()]*\)/, "").strip)
      return false unless parsed[:offset] && parsed[:offset].abs < 24.hours
      return false if parsed[:zone].match?(/[6-9]\d\z/)

      date = mail.date
      return false unless date.respond_to?(:utc) && date.utc_offset == parsed[:offset]
      # Mail rolls 24:00 into tomorrow and ignores a conflicting weekday.
      return false unless parsed.values_at(:year, :mon, :mday) == [ date.year, date.month, date.day ]
      return false unless parsed.values_at(:hour, :min) == [ date.hour, date.min ] && parsed.fetch(:sec, 0) == date.sec
      return false if parsed[:wday] && parsed[:wday] != date.wday

      (date.utc - sent_at).abs <= 24.hours
    end

    # Mail keeps only one of a repeated From or Return-Path, so read them from the source.
    def headers(name)
      raw_headers.filter_map { |key, value| value if key.casecmp?(name) }
    end

    # Our server writes Return-Path at the top.
    def envelope_sender
      headers("Return-Path").first.to_s[/<([^<>]*)>/, 1]
    end

    def from_addresses
      Array(mail[:from]&.addresses)
    rescue NoMethodError
      []
    end

    # Mail reads only the last of a repeated To or Cc
    def addressed_lists = known_lists(Array(mail.to) + Array(mail.cc))

    def claimed_lists
      repeated = %w[To Cc].flat_map { |name| headers(name).flat_map { |value| addresses(name, value) } }
      addressed_lists | known_lists(repeated)
    end

    # Not every program takes a lone CR as the end of a line, so others can see different headers than we do.
    def lone_cr?
      raw.b.lstrip.split(Mail::Message::HEADER_SEPARATOR, 2).first.to_s.match?(/\r(?!\n)/)
    end

    # The address our Postfix saw, nil for mail from a login (login-received.pcre).
    # Only the first header is from Dovecot, everything below the one of Postfix comes from outside.
    def sending_server
      received = headers("Received")
      received.shift if received.first&.match?(/\swith\s+LMTP\s/i)
      received.first.to_s[/\A\s*from\s+\S+\s+\([^()]*\[(?:IPv6:)?([\h.:]+)\]\)/i, 1]
    end

    private

    def known_lists(addresses)
      known = MailingList.email_lookup_index
      addresses.filter_map { |address| known[address.to_s.downcase] }.uniq
    end

    def addresses(name, value)
      field = Mail::Field.new(name, value)
      field.respond_to?(:addresses) ? field.addresses : []
    end

    # the lines as the mail gem split them, with repeated headers
    def raw_headers
      @raw_headers ||= mail.header.raw_source.b.split(Mail::Constants::HEADER_SPLIT).filter_map do |line|
        key, value = line.gsub(/\r?\n/, "").split(":", 2)
        [ key.rstrip, value.strip.force_encoding(Encoding::UTF_8).scrub ] if value
      end
    end
  end
end
