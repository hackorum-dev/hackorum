require "rails_helper"

RSpec.describe FeatureStats::Timeline do
  let(:group) { create(:feature_group, name: "Slot sync") }
  let(:topic) { create(:topic) }
  let(:alice) { create(:person) }
  let(:bob) { create(:person) }

  before { create(:feature_group_topic, feature_group: group, topic: topic) }

  def say(person, at)
    al = create(:alias, person: person)
    create(:message, topic: topic, sender: al, sender_person_id: person.id, created_at: at)
  end

  def credit(person, role, at, topic: self.topic, cherry: nil)
    commit = create(:commit, committed_at: at, cherry_picked_from_sha: cherry)
    create(:commit_topic, commit: commit, topic: topic)
    create(:commit_person, commit: commit, person: person, role: role)
  end

  it "role precedence in one quarter" do
    at = Time.utc(2025, 8, 10)
    say(alice, at)
    credit(alice, "reviewer", at)
    credit(alice, "author", at)
    say(bob, at)
    credit(bob, "reviewer", at)
    say(create(:person), at)
    tl = described_class.new(group)
    cells = tl.rows.to_h { |r| [ r[:person].id, r[:cells]["2025-Q3"] ] }
    expect(cells[alice.id]).to include(role: :authored, messages: 1, authored: 1, reviewed: 1, committed: 0)
    expect(cells[bob.id]).to include(role: :reviewed)
    credit(alice, "committer", at)
    expect(described_class.new(group).rows.find { |r| r[:person] == alice }[:cells]["2025-Q3"][:role]).to eq(:committed)
  end

  it "cells hold only active quarters" do
    say(alice, Time.utc(2023, 2, 1))
    say(alice, Time.utc(2024, 8, 1))
    cells = described_class.new(group).rows[0][:cells]
    expect(cells.keys).to contain_exactly("2023-Q1", "2024-Q3")
    expect(cells["2023-Q4"]).to be_nil
    expect(cells.key?("2023-Q4")).to be(false)
  end

  it "discussed when only messages" do
    say(alice, Time.utc(2025, 8, 10))
    row = described_class.new(group).rows.first
    expect(row[:cells]["2025-Q3"][:role]).to eq(:discussed)
  end

  it "ordered by first activity" do
    say(bob, Time.utc(2024, 2, 1))
    say(alice, Time.utc(2023, 2, 1))
    say(bob, Time.utc(2024, 3, 1))
    tl = described_class.new(group)
    expect(tl.rows.map { |r| r[:person].id }).to eq([ alice.id, bob.id ])
    expect(tl.quarters.first).to eq("2023-Q1")
    expect(tl.totals).to include("2023-Q1" => 1, "2024-Q1" => 2)
  end

  it "ignores back-patch copies" do
    credit(alice, "committer", Time.utc(2025, 8, 10), cherry: "abc")
    say(alice, Time.utc(2025, 8, 10))
    expect(described_class.new(group).rows.first[:cells]["2025-Q3"]).to include(role: :discussed, committed: 0)
  end

  it "marks cycle starts by quarter" do
    create(:release_tag, name: "REL_18_BETA1", released_at: Time.utc(2025, 5, 5))
    create(:release_tag, name: "REL_19_BETA1", released_at: Time.utc(2026, 6, 1))
    expect(described_class.new(group).cycle_starts).to include("2025-Q2" => "PG19", "2026-Q2" => "PG20")
  end
end
