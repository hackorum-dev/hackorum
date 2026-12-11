module BotGuardRequestHelpers
  def read_visitor_cookie(raw = cookies["hk_v"])
    jar = ActionDispatch::Request.new(Rails.application.env_config.merge("HTTP_COOKIE" => "hk_v=#{Rack::Utils.escape(raw)}")).cookie_jar
    BotGuard::VisitorCookie.read(jar, Time.current)
  end

  def verify_cookie!(at: Time.current)
    get "/" if cookies["hk_v"].blank?
    current = read_visitor_cookie
    raise "no hk_v cookie to verify" unless current

    jar = ActionDispatch::TestRequest.create.cookie_jar
    visitor = BotGuard::VisitorCookie.write(jar, current.with(verified_at: at))
    cookies["hk_v"] = jar["hk_v"]
    visitor
  end
end

RSpec.configure do |config|
  config.include BotGuardRequestHelpers, type: :request
  config.after { BotGuard.reset! }
end
