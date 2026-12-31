module OAuth
  module Scopes
    DEFAULT    = "email,profile".freeze
    GMAIL_SEND = "https://www.googleapis.com/auth/gmail.send".freeze
    SEND       = "email profile #{GMAIL_SEND}".freeze
  end
end
