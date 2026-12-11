module BotGuardHelper
  def bot_guard_check_tag
    return unless request.env["hackorum.bot_guard.check"]

    content_tag(:script, BotGuard.check_script.html_safe, data: { hk_mode: "page" })
  end
end
