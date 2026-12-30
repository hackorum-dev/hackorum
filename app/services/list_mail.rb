# frozen_string_literal: true

# Only mail that the mail server marked as a list delivery is imported.
module ListMail
  MODES = %w[log enforce].freeze
  REFUSED = "Refused"
  ACCEPTED = "Accepted"
  JUNK = "Junk"

  class ConfigError < StandardError; end
end
