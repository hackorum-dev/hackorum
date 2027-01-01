require "rails_helper"

RSpec.describe "Client address", type: :request do
  %w[on log off].each do |mode|
    it "keeps the peer or forwarded address in #{mode} mode" do
      BotGuard.reset!(BotGuard::Settings.from_env({ "BOT_GUARD" => mode }))
      [ nil, "172.18.0.1", "198.51.100.1" ].each do |forwarded|
        headers = { "X-Forwarded-For" => forwarded }.compact
        [
          {},
          { "Client-IP" => "203.0.113.1" },
          { "Forwarded" => "for=203.0.113.1" },
          { "Forwarded" => "for=unknown" },
          { "Forwarded" => 'for="[2001:db8::1]";proto=https' }
        ].each do |extra|
          get "/api/v1/mailing_lists", headers: headers.merge(extra),
            env: { "REMOTE_ADDR" => "172.18.0.2" }
          expect(response).to have_http_status(:ok)
          expect(request.remote_ip).to eq(forwarded || "172.18.0.2")
        end
      end
    end
  end
end
