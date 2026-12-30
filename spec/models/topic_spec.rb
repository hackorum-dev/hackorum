require 'rails_helper'

RSpec.describe Topic, type: :model do
  describe "merge functionality" do
    describe "#final_topic" do
      it "returns self for active topics" do
        topic = create(:topic)
        expect(topic.final_topic).to eq(topic)
      end

      it "follows merge chains" do
        final_target = create(:topic)
        intermediate = create(:topic, merged_into_topic: final_target)
        topic = create(:topic, merged_into_topic: intermediate)

        expect(topic.final_topic).to eq(final_target)
      end
    end

    describe ".normalize_title" do
      it "removes Re: prefix" do
        expect(Topic.normalize_title("Re: Some subject")).to eq("Some subject")
      end

      it "normalizes whitespace" do
        expect(Topic.normalize_title("  Subject  with   spaces  ")).to eq("Subject with spaces")
      end
    end

    describe ".suggest_merge_targets" do
      it "suggests topics with similar titles" do
        target = create(:topic, title: "PostgreSQL Performance Tuning")
        source = create(:topic, title: "Re: PostgreSQL Performance Tuning")

        suggestions = Topic.suggest_merge_targets(source)
        expect(suggestions).to include(target)
      end

      it "excludes the source topic from suggestions" do
        source = create(:topic, title: "PostgreSQL Performance Tuning")

        suggestions = Topic.suggest_merge_targets(source)
        expect(suggestions).not_to include(source)
      end

      it "excludes merged topics" do
        merged_topic = create(:topic, title: "PostgreSQL Performance Tuning", merged_into_topic: create(:topic))
        source = create(:topic, title: "Re: PostgreSQL Performance Tuning")

        suggestions = Topic.suggest_merge_targets(source)
        expect(suggestions).not_to include(merged_topic)
      end
    end
  end

  describe "slug" do
    it "stores blank as nil" do
      topic = create(:topic, slug: "  ")
      expect(topic.reload.slug).to be_nil
    end

    it "accepts my-feature_2.0" do
      expect(build(:topic, slug: "my-feature_2.0")).to be_valid
    end

    [ "a", "1abc", "t123", "latest", "a..b" ].each do |bad|
      it "rejects #{bad.inspect}" do
        expect(build(:topic, slug: bad)).not_to be_valid
      end
    end
  end

  describe "#slug_editable_by?" do
    let(:topic) { create(:topic) }

    it "allows the creator's user" do
      expect(topic.slug_editable_by?(create(:user, person: topic.creator_person))).to be(true)
    end

    it "allows admins" do
      expect(topic.slug_editable_by?(create(:user, admin: true))).to be(true)
    end

    it "denies other users" do
      expect(topic.slug_editable_by?(create(:user))).to be(false)
    end

    it "denies non-admin users whose person_id is nil even if creator_person_id is nil" do
      unsaved_topic = Topic.new(title: "Unsaved", creator_person_id: nil)
      user_without_person = create(:user, person: nil, admin: false)
      admin_without_person = create(:user, person: nil, admin: true)

      expect(unsaved_topic.slug_editable_by?(user_without_person)).to be(false)
      expect(unsaved_topic.slug_editable_by?(admin_without_person)).to be(true)
    end

    it "denies nil" do
      expect(topic.slug_editable_by?(nil)).to be(false)
    end
  end

  describe ".not_ignored_by" do
    it "leaves out the topics the user ignores, unless starred, and keeps the other scopes" do
      user = create(:user)
      plain, ignored, kept, hidden = Array.new(4) { create(:topic) }
      hidden.update!(hidden_by_default: true)
      [ ignored, kept, hidden ].each { |topic| create(:topic_ignore, user: user, topic: topic) }
      create(:topic_star, user: user, topic: kept)
      create(:topic_ignore, user: create(:user), topic: plain)

      expect(Topic.not_ignored_by(user)).to contain_exactly(plain, kept)
      expect(Topic.where(id: [ ignored, kept ]).not_ignored_by(user)).to contain_exactly(kept)
    end
  end
end
