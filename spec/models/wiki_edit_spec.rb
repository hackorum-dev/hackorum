require "rails_helper"

RSpec.describe WikiEdit do
  it "rejects a row with both topic and feature group" do
    edit = build(:wiki_edit, domain: "tree", kind: "rename", topic: create(:topic), feature_group: create(:feature_group))
    expect(edit).not_to be_valid
    expect { edit.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid)
  end

  it "rejects a row with neither topic nor feature group" do
    expect(build(:wiki_edit, topic: nil)).not_to be_valid
  end

  it "rejects a kind of another domain" do
    expect(build(:wiki_edit, domain: "tree", topic: nil, feature_group: create(:feature_group), kind: "link_add")).not_to be_valid
    expect(build(:wiki_edit, domain: "tree", kind: "link_add", topic: create(:topic))).not_to be_valid
    expect(build(:wiki_edit, domain: "bug", kind: "link_add", topic: create(:topic))).to be_valid
  end

  it "knows human and revertible kinds per domain" do
    expect(build(:wiki_edit, domain: "classification", kind: "group")).to be_human.and be_revertible
    expect(build(:wiki_edit, domain: "classification", kind: "group_auto")).not_to be_human
    expect(build(:wiki_edit, domain: "bug", kind: "llm_rerun")).not_to be_revertible
  end

  it "endorsing_since filters by domain human kinds and time" do
    topic = create(:topic)
    old = create(:wiki_edit, topic:, kind: "agree", created_at: 2.days.ago)
    fresh = create(:wiki_edit, topic:, kind: "edit")
    create(:wiki_edit, topic:, kind: "llm_rerun", user: nil)
    create(:wiki_edit, topic:, kind: "link_add", endorses: false)
    group = create(:wiki_edit, topic:, domain: "classification", kind: "group")
    create(:wiki_edit, topic:, domain: "classification", kind: "group_auto", user: nil)

    bug = WikiEdit.domain("bug").where(topic_id: topic.id)
    expect(bug.endorsing_since(nil)).to contain_exactly(old, fresh)
    expect(bug.endorsing_since(1.day.ago)).to contain_exactly(fresh)
    expect(WikiEdit.domain("classification").where(topic_id: topic.id).endorsing_since(nil)).to contain_exactly(group)
  end
end
