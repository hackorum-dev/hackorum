# frozen_string_literal: true

require "rails_helper"

RSpec.describe User, "mention restriction", type: :model do
  let(:user) { create(:user) }
  let(:teammate) { create(:user) }
  let(:non_teammate) { create(:user) }
  let(:team) { create(:team) }

  before do
    create(:team_member, team: team, user: user)
    create(:team_member, team: team, user: teammate)
  end

  describe "#mentionable_by?" do
    context "when mention_restriction is anyone" do
      it "allows anyone to mention" do
        expect(user.mentionable_by?(teammate)).to be(true)
        expect(user.mentionable_by?(non_teammate)).to be(true)
      end
    end

    context "when mention_restriction is teammates_only" do
      before { user.update!(mention_restriction: :teammates_only) }

      it "allows teammates to mention" do
        expect(user.mentionable_by?(teammate)).to be(true)
      end

      it "blocks non-teammates from mentioning" do
        expect(user.mentionable_by?(non_teammate)).to be(false)
      end
    end
  end
end
