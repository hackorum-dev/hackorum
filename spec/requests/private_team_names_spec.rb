require "rails_helper"

RSpec.describe "Private team names", type: :request do
  team_routes = Rails.application.routes.routes.filter_map do |route|
    path = route.path.spec.to_s.delete_suffix("(.:format)")
    next unless path.match?(%r{\A/team/:name|\A/settings/teams/:(id|team_id)})

    [ route.verb.downcase, path ]
  end

  let(:team) { create(:team, name: "hidden-team") }
  let(:admin) { create(:user) }
  let(:viewer) { create(:user) }

  before { create(:team_member, team: team, user: admin, role: "admin") }

  def url_for_team(path, name:, id:)
    path.sub(":name", name)
        .sub(%r{(/settings/teams)/:(id|team_id)}, "\\1/#{id}")
        .sub(":id", team.team_members.first.id.to_s)
        .sub(":date", "2026-01-02").sub(":year", "2026").sub(":month", "1").sub(":week", "1")
  end

  def answer(verb, path, **target)
    public_send(verb, url_for_team(path, **target), params: { role: "member", username: "x", team: { visibility: "open" } })
    [ response.status, response.location, response.media_type, response.body, flash.to_h ]
  end

  it "covers the pages, settings and nested routes" do
    expect(team_routes.map(&:last)).to include("/team/:name", "/team/:name/commits", "/settings/teams/:id",
                                               "/settings/teams/:team_id/team_members/:id",
                                               "/settings/teams/:team_id/invitations",
                                               "/settings/teams/:team_id/saved_searches/:id/edit")
  end

  team_routes.each do |verb, path|
    it "answers #{verb.upcase} #{path} the same for a private and an unknown team" do
      unknown = { name: "no-such-team", id: team.id + 1000 }
      private_team = { name: team.name, id: team.id }

      expect(answer(verb, path, **private_team)).to eq(answer(verb, path, **unknown))
      expect(response).to redirect_to(new_session_path)

      sign_in_as(viewer)
      expect(answer(verb, path, **private_team)).to eq(answer(verb, path, **unknown))
      expect(response).to have_http_status(:not_found)
      expect(team.reload).to be_visibility_private
    end
  end

  it "still says that only admins can change a visible team" do
    team.update!(visibility: :visible)
    sign_in_as(viewer)

    patch settings_team_path(team), params: { team: { visibility: "open" } }

    expect(response).to redirect_to(settings_team_path(team))
    expect(flash[:alert]).to eq("Admins only")
  end
end
