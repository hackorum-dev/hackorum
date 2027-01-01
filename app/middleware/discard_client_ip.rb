class DiscardClientIp
  def initialize(app)
    @app = app
  end

  def call(env)
    env.delete("HTTP_CLIENT_IP")
    env.delete("HTTP_FORWARDED")
    @app.call(env)
  end
end
