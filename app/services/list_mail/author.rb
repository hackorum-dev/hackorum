# frozen_string_literal: true

module ListMail
  # Only a DKIM signature of its domain proves a From address.
  module Author
    GOOGLE_WORKSPACE = /\A([a-z0-9-]+)\.\d+\.gappssmtp\.com\z/

    def self.trusted?(incoming, dkim_domains)
      return false if incoming.lone_cr? || !incoming.headers("From").one?

      addresses = incoming.from_addresses
      return false unless addresses.one?

      domain = addresses.first.to_s.downcase[/@([^@\s]+)\z/, 1]
      domain.present? && dkim_domains.any? { |signer| signs_for?(signer.downcase, domain) }
    end

    def self.signs_for?(signer, domain)
      return true if domain == signer || domain.end_with?(".#{signer}")

      # a dot and a hyphen look the same in this name, so only for domains with two labels
      name = GOOGLE_WORKSPACE.match(signer)&.captures&.first
      name.present? && domain.count(".") == 1 && name == domain.tr(".", "-")
    end
    private_class_method :signs_for?
  end
end
