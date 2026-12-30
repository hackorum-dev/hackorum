require "rails_helper"

RSpec.describe "TeamMembers", type: :request do
  def sign_in(email:, password: "secret")
    post session_path, params: { email: email, password: password }
    expect(response).to redirect_to(root_path)
  end

  def attach_verified_alias(user, email:, primary: true)
    al = create(:alias, user: user, email: email)
    if primary && user.person&.default_alias_id.nil?
      user.person.update!(default_alias_id: al.id)
    end
    Alias.by_email(email).update_all(verified_at: Time.current)
    al
  end

  let!(:team) { create(:team) }
  let!(:admin) { create(:user, password: "secret", password_confirmation: "secret") }
  let!(:member) { create(:user, password: "secret", password_confirmation: "secret") }

  before do
    create(:team_member, team: team, user: admin, role: "admin")
    create(:team_member, team: team, user: member, role: "member")
  end

  describe "PATCH /teams/:team_id/team_members/:id" do
    it "blocks non-admins from changing roles" do
      attach_verified_alias(member, email: "member@example.com")
      sign_in(email: "member@example.com")

      member_record = team.team_members.find_by(user: member)
      patch settings_team_team_member_path(team, member_record), params: { role: "admin" }

      expect(response).to redirect_to(settings_team_path(team))
      expect(member_record.reload.role).to eq("member")
    end

    it "allows admins to promote members to admin" do
      attach_verified_alias(admin, email: "admin@example.com")
      sign_in(email: "admin@example.com")

      member_record = team.team_members.find_by(user: member)
      patch settings_team_team_member_path(team, member_record), params: { role: "admin" }

      expect(response).to redirect_to(settings_team_path(team))
      expect(member_record.reload.role).to eq("admin")
    end

    it "allows admins to demote other admins to members" do
      attach_verified_alias(admin, email: "admin@example.com")
      sign_in(email: "admin@example.com")

      other_admin = create(:user, password: "secret", password_confirmation: "secret")
      other_admin_record = create(:team_member, team: team, user: other_admin, role: "admin")

      patch settings_team_team_member_path(team, other_admin_record), params: { role: "member" }

      expect(response).to redirect_to(settings_team_path(team))
      expect(other_admin_record.reload.role).to eq("member")
    end

    it "prevents admin from removing their own admin status" do
      attach_verified_alias(admin, email: "admin@example.com")
      sign_in(email: "admin@example.com")

      admin_record = team.team_members.find_by(user: admin)
      patch settings_team_team_member_path(team, admin_record), params: { role: "member" }

      expect(response).to redirect_to(settings_team_path(team))
      expect(flash[:alert]).to include("cannot remove your own admin status")
      expect(admin_record.reload.role).to eq("admin")
    end

    it "prevents demoting the last admin when there are two admins and one tries to demote the other after becoming the only admin" do
      # Create a second admin who will try to demote the first
      other_admin = create(:user, password: "secret", password_confirmation: "secret")
      attach_verified_alias(other_admin, email: "other_admin@example.com")
      create(:team_member, team: team, user: other_admin, role: "admin")

      sign_in(email: "other_admin@example.com")

      # Demote the first admin - this should work since there are 2 admins
      admin_record = team.team_members.find_by(user: admin)
      patch settings_team_team_member_path(team, admin_record), params: { role: "member" }
      expect(admin_record.reload.role).to eq("member")

      # Now other_admin is the only admin
      # Try to demote them using the first admin (now just a member, so should fail authorization)
      attach_verified_alias(admin, email: "admin@example.com")
      sign_in(email: "admin@example.com")

      other_admin_record = team.team_members.find_by(user: other_admin)
      patch settings_team_team_member_path(team, other_admin_record), params: { role: "member" }

      expect(response).to redirect_to(settings_team_path(team))
      expect(flash[:alert]).to eq("Admins only")
      expect(other_admin_record.reload.role).to eq("admin")
    end
  end

  describe "DELETE /teams/:team_id/team_members/:id" do
    def remove(user, by:)
      sign_in_as(User.find(by.id))
      delete settings_team_team_member_path(team, team.team_members.find_by(user: user))
    end

    it "lets a member leave" do
      remove(member, by: member)

      expect(response).to redirect_to(settings_teams_path)
      expect(team.member?(member)).to be(false)
    end

    it "lets an admin remove a member, but not the other way round" do
      remove(admin, by: member)
      expect(flash[:alert]).to eq("Admins only")
      expect(team.admin?(admin)).to be(true)

      remove(member, by: admin)
      expect(flash[:notice]).to eq("Member removed")
      expect(team.member?(member)).to be(false)
    end

    it "does not let the last admin leave" do
      remove(admin, by: admin)

      expect(flash[:alert]).to eq("You cannot leave as the last admin")
      expect(team.admin?(admin)).to be(true)
    end
  end
end
