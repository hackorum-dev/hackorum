require "rails_helper"

RSpec.describe "Team invitations", type: :request do
  let(:admin) { create(:user, username: "Boss") }
  let!(:invited) { create(:user, username: "Newcomer") }
  let(:team) { create(:team, name: "crew") }

  before { create(:team_member, team: team, user: admin, role: "admin") }

  # a fresh record, the association caches of the last request are gone
  def as(user)
    sign_in_as(User.find(user.id))
    yield
  end

  def invite(name = "newcomer", by: admin, to: team)
    as(by) { post settings_team_invitations_path(to), params: { username: name } }
    said
  end

  # the flash also holds the message of the request before
  def said = flash.to_session_value&.fetch("flashes")&.values&.first

  def invitation = TeamInvitation.find_by(user: invited, team: team)

  def accept(id, by: invited) = as(by) { post accept_settings_invitation_path(id) }

  def decline(id, by: invited) = as(by) { post decline_settings_invitation_path(id) }

  def withdraw(id, by: admin) = as(by) { delete settings_team_invitation_path(team, id) }

  describe "inviting" do
    it "stores an invitation and no membership" do
      expect(invite(" NEWCOMER ")).to eq("Newcomer was invited")

      expect(response).to redirect_to(settings_team_path(team))
      expect(invitation).to have_attributes(inviter: admin)
      expect(team.member?(invited)).to be(false)
    end

    it "says what is wrong with a name, stores nothing and does not count it" do
      create(:user, username: "gone", deleted_at: Time.current)
      create(:user, username: "unverified", verified_at: nil)
      create(:team_invitation, team: team, user: create(:user, username: "waiting"))
      create(:team, name: "other-team")
      unknown = "There is no active user with this name"
      expected = {
        "nobody" => unknown, "" => unknown, "   " => unknown, "gone" => unknown, "unverified" => unknown, "other-team" => unknown,
        "boss" => "Boss is already a member", "waiting" => "waiting is already invited"
      }

      expect { expect(expected.keys.index_with { |name| invite(name) }).to eq(expected) }.not_to change(TeamInvitation, :count)
      expect(admin.reload).to have_attributes(team_invites_since: nil, team_invites_count: 0)
    end

    it "is for admins of the team only" do
      member = create(:team_member, team: team).user

      expect(invite(by: member)).to eq("Admins only")
      expect(TeamInvitation.count).to eq(0)
    end

    it "follows the account and not the name" do
      invite
      invited.update!(username: "renamed")
      create(:user, username: "newcomer")
      as(admin) { get settings_team_path(team) }
      expect(response.body).to include("renamed")

      invited.update_columns(username: nil)
      as(admin) { get settings_team_path(team) }
      expect(response.body).to include("User without a username")

      accept(invitation.id)
      expect(team.member?(invited)).to be(true)
    end

    it "has no way to add a member directly" do
      as(admin) { post "/settings/teams/#{team.id}/team_members", params: { username: "newcomer" } }

      expect(response).to have_http_status(:not_found)
      expect(team.member?(invited)).to be(false)
    end
  end

  describe "the limit of a sender" do
    let(:names) { Array.new(21) { |n| create(:user, username: "user-#{n}").username } }
    let(:refused) { "You can send 20 invitations in 24 hours, try again later" }

    it "is 20 over all teams until 24 hours after the first one, whatever happens to them" do
      start = Time.current.change(usec: 0)
      other = create(:team)
      create(:team_member, team: other, user: admin, role: "admin")

      travel_to(start) { names.first(10).each { |name| invite(name, to: other) } }
      travel_to(start + 1.hour) do
        names[10, 10].each { |name| invite(name) }
        expect(TeamInvitation.count).to eq(20)

        as(admin) { delete settings_team_path(other) }
        withdraw(team.team_invitations.first.id)
        last = team.team_invitations.last
        decline(last.id, by: last.user)
        expect(TeamInvitation.count).to eq(8)
      end

      travel_to(start + 24.hours - 1.second) { expect(invite(names.last)).to eq(refused) }
      travel_to(start + 24.hours) { expect(invite(names.last)).to eq("user-20 was invited") }
      expect(admin.reload).to have_attributes(team_invites_since: start + 24.hours, team_invites_count: 1)
    end

    it "does not hold back other admins" do
      admin.update_columns(team_invites_since: 1.hour.ago, team_invites_count: 20)
      other = create(:team_member, team: team, role: "admin").user

      expect(invite).to eq(refused)
      expect(invite(by: other)).to eq("Newcomer was invited")
    end
  end

  describe "answering" do
    it "makes an ordinary member of a private team by accepting" do
      invite
      accept(invitation.id)

      expect(response).to redirect_to(settings_team_path(team))
      expect(team.team_members.find_by(user: invited)).to be_role_member
      expect(TeamInvitation.count).to eq(0)
      as(invited) { get settings_team_path(team) }
      expect(response).to have_http_status(:ok)
    end

    it "removes the invitation by declining, and the user can be invited again" do
      invite
      decline(invitation.id)

      expect(response).to redirect_to(settings_teams_path)
      expect(invitation).to be_nil
      expect(team.member?(invited)).to be(false)
      expect(invite).to eq("Newcomer was invited")
    end

    it "gives the same 404 for every id that is not an open invitation of the user" do
      stranger = create(:user)
      withdrawn, answered, foreign = Array.new(3) { create(:team_invitation, user: invited) }
      foreign.update!(user: stranger)
      TeamRoster.accept!(answered.id, user: invited)
      withdrawn.destroy!

      answers = [ withdrawn.id, answered.id, foreign.id, foreign.id + 1000 ].flat_map do |id|
        [ method(:accept), method(:decline) ].map do |answer|
          answer.call(id)
          [ response.status, response.body, said ]
        end
      end

      expect(answers.uniq.size).to eq(1)
      expect(answers.first.first).to eq(404)
      expect(TeamInvitation.all).to eq([ foreign ])
      expect(TeamMember.where(user: invited).count).to eq(1)
    end

    it "does not work with an API token" do
      open_invitation = create(:team_invitation, team: team, user: invited)
      _token, secret = ApiToken.issue!(user: invited, name: "agent")

      post accept_settings_invitation_path(open_invitation), headers: { "Authorization" => "Bearer #{secret}" }
      expect(response).to redirect_to(new_session_path)
      post decline_settings_invitation_path(open_invitation), headers: { "Authorization" => "Bearer #{secret}" }
      expect(response).to redirect_to(new_session_path)
      expect(open_invitation.reload).to be_present
    end
  end

  describe "withdrawing" do
    it "is for admins, and says if the invitation is gone" do
      member = create(:team_member, team: team).user
      invite
      id = invitation.id

      withdraw(id, by: member)
      expect(said).to eq("Admins only")
      withdraw(id)
      expect(said).to eq("Invitation withdrawn")
      withdraw(id)
      expect(said).to eq("This invitation is not open any more")
    end

    it "does not reach the invitations of other teams" do
      other = create(:team_invitation)

      withdraw(other.id)

      expect(said).to eq("This invitation is not open any more")
      expect(other.reload).to be_present
    end
  end

  describe "pages" do
    let!(:open_invitation) { create(:team_invitation, team: team, user: invited, inviter: admin) }

    it "shows the invited user the number, the team, the sender and what is shared" do
      as(invited) { get settings_teams_path }

      page = Nokogiri::HTML(response.body)
      expect(page.css(".mobile-nav-toggle .nav-badge, .nav-overflow-toggle .nav-badge").map(&:text)).to eq(%w[1 1])
      expect(page.css("a.nav-link[href='#{settings_root_path}'] .nav-badge").map(&:text)).to eq(%w[1 1])
      expect(page.at_css(".settings-nav-link[href='#{settings_teams_path}'] .nav-badge").text).to eq("1")
      expect(page.at_css(".member-item").text).to include("crew", "invited by Boss")
      expect(page.text).to include("everybody who joins later", "make a private team visible later")
    end

    it "shows the number on other pages, and nothing to others" do
      as(invited) { get help_path("privacy") }
      expect(response.body).to include("1 open team invitation")
      as(admin) { get help_path("privacy") }
      expect(response.body).not_to include("open team invitation")
    end

    it "says if the sender has no username or is gone" do
      admin.update_columns(username: nil)
      as(invited) { get settings_teams_path }
      expect(response.body).to include("a user without a username")

      open_invitation.update!(inviter: nil)
      as(invited) { get settings_teams_path }
      expect(response.body).to include("the sender is not known any more")
    end

    it "shows the list only to admins of the team, with the username only" do
      create(:alias, user: invited, person: invited.person, name: "Display Name", email: "private@example.com")
      invited.person.update!(default_alias_id: Alias.last.id)
      as(admin) { get settings_team_path(team) }
      expect(response.body).to include("Newcomer", "Withdraw")
      expect(response.body).not_to include("Display Name")
      expect(response.body).not_to include("private@example.com")

      team.update!(visibility: :open)
      [ create(:team_member, team: team).user, create(:user) ].each do |user|
        as(user) { get settings_team_path(team) }
        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("Newcomer")
      end
    end
  end

  # every reader of team_members, before and after each step
  describe "what the membership gives" do
    let(:topic) { create(:topic) }
    let(:message) { create(:message, topic: topic) }

    before do
      team.update!(visibility: :visible)
      create(:alias, :with_sent_messages, user: invited, person: invited.person, email: "newcomer@example.com")
      invited.person.update!(default_alias_id: invited.aliases.first.id)
      invited.update!(mention_restriction: "teammates_only")
      TopicStar.create!(user: invited, topic: topic)
      TeamFeature.create!(team: team, feature: "email_sending")
      create(:saved_search, name: "crew search", scope: "team", team: team)
      NoteBuilder.new(author: admin).create!(topic: topic, body: "@crew look #crewtag")
    end

    def effects
      boss, user = User.find(admin.id), User.find(invited.id)
      resolver = Search::ValueResolver.new(user: boss)
      starred = Search::QueryBuilder.new(ast: Search::QueryParser.new.parse("starred:crew"), user: boss).build.relation
      as(boss) { get person_path("newcomer@example.com") }
      {
        state: resolver.resolve_state_subject("crew").user_ids.include?(user.id),
        starred: starred.exists?(topic.id),
        starrers: TopicListPersonalization.new(user: boss, topics: [ topic ]).star_data_for(topic)[:team_starrers].any?,
        mention: user.mentionable_by?(boss),
        feature: user.has_feature?(:email_sending),
        feature_list: Feature.access_by_user("email_sending").key?(user.id),
        note: Note.visible_to(user).exists?,
        saved_search: SavedSearch.visible_to(user).exists?(name: "crew search"),
        api_saved_search: Api::SavedSearchList.new(user).entries.any? { |_search, of| of == team },
        mentions_team: team.mentionable_by?(user),
        profile: response.body.include?(team_profile_path("crew"))
      }
    end

    it "starts with accepting and ends with leaving" do
      nothing = effects
      expect(nothing.values.uniq).to eq([ false ])

      invite
      expect(effects).to eq(nothing)
      decline(invitation.id)
      expect(effects).to eq(nothing)
      invite
      withdraw(invitation.id)
      expect(effects).to eq(nothing)

      invite
      accept(invitation.id)
      member = effects
      expect(member.values.uniq).to eq([ true ]), member.inspect

      as(invited) { delete settings_team_team_member_path(team, team.team_members.find_by(user: invited)) }
      expect(said).to eq("You left the team")
      expect(effects).to eq(nothing)
    end
  end
end
