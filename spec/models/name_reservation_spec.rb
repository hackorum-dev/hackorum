# frozen_string_literal: true

require "rails_helper"

RSpec.describe NameReservation, type: :model do
  let(:user) { create(:user) }
  let(:team) { Team.create!(name: "team1") }

  it "reserves and prevents duplicates across owners" do
    NameReservation.reserve!(name: "test", owner: user)
    expect {
      NameReservation.reserve!(name: "test", owner: team)
    }.to raise_error(ActiveRecord::RecordInvalid)
  end

  describe "reserved names" do
    it "refuses to reserve global" do
      user = create(:user)
      expect {
        described_class.reserve!(name: "Global", owner: user)
      }.to raise_error(ActiveRecord::RecordInvalid)
    end

    it "makes global an invalid username and team name" do
      user = build(:user, username: "global")
      team = build(:team, name: "global")

      expect(user).not_to be_valid
      expect(user.errors[:username]).to include("is reserved")
      expect(team).not_to be_valid
      expect(team.errors[:name]).to include("is reserved")
    end

    it "blocks role names for users and teams but lets reserve! take them" do
      expect(described_class.role_name?(" Info ")).to be(true)
      expect(described_class.reserved?("info")).to be(false)
      user = build(:user, username: "info")
      expect(user).not_to be_valid
      expect(user.errors[:username]).to include("is reserved")
      expect(build(:team, name: "Security").tap(&:valid?).errors[:name]).to include("is reserved")
      expect { described_class.reserve!(name: "info", owner: create(:user)) }.not_to raise_error
    end

    it "refuses the names that look like the operator of the site" do
      %w[administrator Root ssladmin].each do |name|
        expect(build(:user, username: name).tap(&:valid?).errors[:username]).to include("is reserved")
        expect(build(:team, name: name).tap(&:valid?).errors[:name]).to include("is reserved")
      end
    end

    it "leaves an existing holder of a role name alone" do
      user = create(:user)
      user.update_columns(username: "admin")
      user.reload
      expect(user.update(aware_before: Time.current)).to be(true)
    end
  end
end
