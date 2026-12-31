# deliver_now only: deliver_later would log and persist the raw token as job args
class UserMailer < ApplicationMailer
  def verification_email(token, raw)
    @token = token
    @email = token.email
    @token_url = verification_url(token: raw)

    case token.purpose
    when "add_alias"
      @account_label = account_label_for(token.user)
      mail to: token.email,
           subject: "Confirm adding this email to your Hackorum account",
           template_name: "add_alias_verification"
    else
      mail to: token.email,
           subject: "Complete your Hackorum registration",
           template_name: "register_verification"
    end
  end

  def password_reset(token, raw)
    @token_url = edit_password_url(token: raw)
    mail to: token.email, subject: "Reset your password"
  end

  def access_changed(access_mail)
    mail(to: access_mail.recipient, subject: access_mail.subject, body: access_mail.body, content_type: "text/plain")
  end

  private

  def account_label_for(user)
    return "your account" unless user

    user.username.presence || user.primary_alias&.email.presence || "account ##{user.id}"
  end
end
