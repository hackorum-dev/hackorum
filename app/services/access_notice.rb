# frozen_string_literal: true

# Tells the owner of an account about a change of the access to it.
# Made before the change and under the lock of the account: the mail goes to the primary address from before.
class AccessNotice
  include Rails.application.routes.url_helpers

  # for what an admin does with the person of an account, under the lock of the person
  def self.watch_primary(person)
    user = User.active.find_by(person_id: person.id)
    return yield unless user

    notice = new(user)
    before = user.primary_alias
    yield.tap do
      after = Person.find(person.id).default_alias
      notice.primary_changed(before, after, by_admin: true) if after && !after.same_address?(before)
    end
  end

  def initialize(user)
    @user = user
    @recipient = user.notice_address
    @account = user.username.presence || @recipient
  end

  def password_changed(first:)
    send_mail("password #{first ? 'set' : 'changed'}",
              "The password was #{first ? 'set' : 'changed'}. All other browsers were signed out.")
  end

  def password_reset(address)
    send_mail("password reset",
              "The password was reset with a link that was sent to #{address}. All browsers were signed out.",
              still_working)
  end

  def address_added(address, by_admin: false)
    send_mail("address added", by_admin ? "An administrator added the address #{address}." : added(address))
  end

  def address_removed(address, new_primary: nil)
    send_mail("address removed", "The address #{address} was removed.", new_primary && primary_now(new_primary), administrator: true)
  end

  def primary_changed(before, after, by_admin: false)
    text = "The primary address was changed#{" from #{before.email}" if before} to #{after.email}."
    text += " Later mails like this one go there." if user.verified_address?(after.email)
    text = "An administrator changed the profile of the account. #{text}" if by_admin
    send_mail("primary address changed", text, administrator: true)
  end

  def google_connected(address, address_added:)
    send_mail("Google login connected", connected(address), address_added && added(address))
  end

  def google_disconnected(address)
    send_mail("Google login disconnected", "The Google login #{address} was disconnected.")
  end

  def sending_authorized(address, connected:, address_added:)
    send_mail("sending with Google authorized", "Hackorum was authorized to send mail with the Google login #{address}.",
              connected && connected(address), address_added && added(address))
  end

  def token_created(token)
    reviewer = token.agentic_reviewer
    send_mail("token created", "The #{reviewer ? "token \"#{token.name}\" of the agentic reviewer \"#{reviewer.name}\"" : "API token \"#{token.name}\""} was created.")
  end

  def mailbox_password_changed
    send_mail("mailbox password changed", "The password of the Hackorum mailbox was changed.")
  end

  def account_deleted
    send_mail("account deleted", "The account was deleted.", administrator: true, settings: false)
  end

  private

  attr_reader :user

  def added(address) = "The address #{address} was added."
  def connected(address) = "The Google login #{address} was connected."
  def primary_now(al) = "The primary address is #{al.email} now."

  def still_working
    tokens = user.api_tokens.active.includes(:agentic_reviewer).order(:id).map do |token|
      token.agentic_reviewer ? "#{token.name} (reviewer #{token.agentic_reviewer.name})" : token.name
    end
    <<~TEXT.strip
      API tokens, reviewer tokens, Google logins and the mailbox password still work. The account has:
      - active tokens: #{list(tokens)}
      - Google logins: #{list(user.identities.order(:id).map { |identity| identity.email.presence || identity.uid })}
      - addresses: #{list(user.aliases.verified.order(:verified_at, :id).map { |al| al.email.strip.downcase }.uniq)}
    TEXT
  end

  def list(names) = names.join(", ").presence || "none"

  def send_mail(what, *lines, administrator: false, settings: true)
    return unless @recipient

    AccessMail.create!(recipient: @recipient, subject: "Your Hackorum account: #{what}",
                       body: body(lines, administrator:, settings:))
  end

  def body(lines, administrator:, settings:)
    advice = []
    if settings
      advice << "If this was not you: change the password, and look through the addresses, Google logins and tokens " \
                "in the settings:\n#{settings_account_url}"
    end
    if administrator
      advice << "#{settings ? 'If you can not get into the account any more' : 'If this was not you'}, write to the administrator. " \
                "The contact is in the privacy policy:\n#{help_url('privacy')}"
    end
    time = Time.current.utc.strftime("%Y-%m-%d %H:%M UTC")
    [ "The access to your Hackorum account #{@account} was changed on #{time}.", *lines.select(&:presence), *advice ].join("\n\n") + "\n"
  end

  def default_url_options = Rails.application.config.action_mailer.default_url_options
end
