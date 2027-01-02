require "digest"
require "mail"

module Outgoing
  class RecipientResolver
    class Error                     < StandardError; end
    class PendingParentError        < Error; end
    class MissingPostAddressError   < Error; end
    class EmptyRecipientsError      < Error; end
    class MissingDevOverrideError   < Error; end
    class RealListAddressInDevError < Error; end

    Recipients = Struct.new(:to, :cc, :skipped_lists, keyword_init: true) do
      def initialize(to:, cc:, skipped_lists: [])
        super(to: to, cc: cc, skipped_lists: skipped_lists)
      end

      def all = to + cc

      def digest
        Digest::SHA256.hexdigest([ Array(to), Array(cc) ].to_json)
      end
    end

    FAKE_ADDRESS_SUFFIX = "@unknown.user"
    DOT_ATOM = "[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*"
    DOMAIN_LABEL = "[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?"
    STRICT_MAILBOX = /\A#{DOT_ATOM}@#{DOMAIN_LABEL}(?:\.#{DOMAIN_LABEL})*\z/

    USER_MESSAGES = {
      PendingParentError => "The message you are replying to is still waiting for confirmation by the mailing list.",
      MissingPostAddressError => "This mailing list isn't configured for sending. An admin must set its post_address.",
      EmptyRecipientsError => "No recipients are left for this reply.",
      MissingDevOverrideError => "Dev mode requires HACKORUM_DEV_REPLY_TO to be set to a single valid email address.",
      RealListAddressInDevError => "Refusing to send: HACKORUM_DEV_REPLY_TO matches a real list address. Change it to a personal mailbox."
    }.freeze

    def self.user_message(error)
      USER_MESSAGES.fetch(error.class, "Could not determine recipients for this reply.")
    end

    def self.for(draft)
      return Recipients.new(to: [ dev_override ], cc: []) if !Rails.env.production? || Hackorum.staging?

      parent = draft.reply_to_message
      raise PendingParentError if parent.pending?

      parent_lists = parent.mailing_lists.to_a.sort_by { |ml| ml.identifier.to_s }

      postable, skipped = parent_lists.partition { |ml| ml.post_address.present? }
      raise MissingPostAddressError if postable.empty?

      seen = Set.new([ draft.sender_alias.email.to_s.strip.downcase ])

      # both picks share seen, so cc never repeats to
      to = pick(seen, [ parent.sender ])
      cc = pick(seen, postable.map(&:post_address) + mentions_for(parent))
      to = cc.shift(1) if to.empty?
      raise EmptyRecipientsError if to.empty? && cc.empty?

      Recipients.new(to: to, cc: cc, skipped_lists: skipped)
    end

    def self.mentions_for(parent)
      if parent.association(:mentions).loaded?
        parent.mentions.sort_by(&:id).filter_map(&:alias)
      else
        parent.mentioned_aliases.order("mentions.id").to_a
      end
    end

    def self.pick(seen, entries)
      entries.filter_map do |entry|
        email = (entry.respond_to?(:email) ? entry.email : entry).to_s.strip
        next if email.blank?
        next if email.downcase.end_with?(FAKE_ADDRESS_SUFFIX)
        next unless seen.add?(email.downcase)
        format_address(entry, email)
      end
    end

    def self.format_address(entry, email)
      name = entry.respond_to?(:name) ? entry.name.to_s.strip : ""
      return email if name.blank? || (entry.respond_to?(:noname?) ? entry.noname? : name == "Noname")
      addr = Mail::Address.new
      addr.address = email
      addr.display_name = name
      # scraped data holds garbage addresses; keep raw email if mail gem mangles it
      addr.address == email ? addr.format : email
    rescue Mail::Field::ParseError
      email
    end

    def self.dev_override
      override = ENV["HACKORUM_DEV_REPLY_TO"].to_s.strip
      raise MissingDevOverrideError if override.blank? || override.match?(/[\r\n]/)

      list = Mail::AddressList.new(override)
      raise MissingDevOverrideError if list.group_names.any?

      parsed = list.addresses
      raise MissingDevOverrideError unless parsed.one?

      address = parsed.first
      mailbox = address.address.to_s
      raise MissingDevOverrideError unless address.raw.to_s.strip == override
      raise MissingDevOverrideError unless mailbox.match?(STRICT_MAILBOX)
      raise MissingDevOverrideError unless override == mailbox || override.end_with?("<#{mailbox}>")

      if MailingList.where(
        "lower(btrim(post_address)) = :addr OR lower(btrim(email)) = :addr OR EXISTS (" \
        "SELECT 1 FROM unnest(COALESCE(alternate_emails, ARRAY[]::varchar[])) AS alt WHERE lower(btrim(alt)) = :addr)",
        addr: mailbox.downcase
      ).exists?
        raise RealListAddressInDevError
      end

      mailbox
    rescue Mail::Field::ParseError
      raise MissingDevOverrideError
    end

    private_class_method :mentions_for, :pick, :format_address, :dev_override
  end
end
