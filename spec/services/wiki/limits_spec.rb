require "rails_helper"

RSpec.describe Wiki::Limits do
  let(:user) { create(:user) }

  def entries(count, by: user, at: Time.current, **attrs)
    topic_id = create(:topic).id
    row = { domain: "bug", topic_id:, kind: "agree", user_id: by.id, diff: {}, created_at: at, updated_at: at }
    WikiEdit.insert_all!([ row.merge(attrs) ] * count)
  end

  describe ".check!" do
    it "refuses the edit after 200 entries within an hour" do
      entries(199)
      expect { described_class.check!(user) }.not_to raise_error
      entries(1)
      expect { described_class.check!(user) }.to raise_error(described_class::Reached, /200 changes in 60 minutes/)
    end

    it "does not count old entries and those of others" do
      entries(200, at: 61.minutes.ago)
      entries(200, by: create(:user))
      expect { described_class.check!(user) }.not_to raise_error
    end

    it "does not hold for admins" do
      entries(200)
      user.update!(admin: true)
      expect { described_class.check!(user) }.not_to raise_error
    end
  end

  describe ".nodes_problem" do
    let(:group) { create(:feature_group) }
    let(:created) { { domain: "tree", kind: "create", topic_id: nil, feature_group_id: group.id } }

    it "names the limit after 20 new nodes within a day" do
      entries(19, **created)
      entries(20, **created, kind: "rename")
      expect(described_class.nodes_problem(user)).to be_nil
      entries(1, **created)
      expect(described_class.nodes_problem(user)).to match(/20 new areas and features in 24 hours/)
    end

    it "does not count old nodes and does not hold for admins" do
      entries(20, **created, at: 25.hours.ago)
      expect(described_class.nodes_problem(user)).to be_nil
      entries(20, **created)
      user.update!(admin: true)
      expect(described_class.nodes_problem(user)).to be_nil
    end
  end
end
