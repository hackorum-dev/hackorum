require "rails_helper"

RSpec.describe Bugs::Timeline do
  def facts(**attrs)
    create(:bug_thread, topic: create(:topic), **attrs)
  end

  let(:admin) { Bugs::Visibility.new(create(:user, admin: true)) }

  it "timeline hides held threads from members" do
    travel_to Time.zone.local(2023, 4, 15) do
      a = facts(reported_at: Time.zone.local(2023, 2, 10), fixed_at: Time.zone.local(2023, 3, 1))
      held = facts(reported_at: Time.zone.local(2023, 2, 11))
      create(:bug_state, topic_id: held.topic_id)
      create(:triage_hold, topic_id: held.topic_id)
      member = Bugs::Timeline.new(Bugs::Visibility.new(create(:user))).monthly
      expect(member).to include(categories: %w[2023-02 2023-03 2023-04], reported: [ 1, 0, 0 ], closed: [ 0, 1, 0 ], open: [ false, false, true ])
      expect(Bugs::Timeline.new(Bugs::Visibility.new(create(:user, admin: true))).monthly[:reported]).to eq([ 2, 0, 0 ])
    end
  end

  it "skips threads reported before SINCE and works empty" do
    travel_to Time.zone.local(2023, 3, 2) do
      facts(reported_at: Time.zone.local(2022, 5, 1))
      expect(described_class.new(admin).monthly).to eq(
        categories: %w[2023-02 2023-03], reported: [ 0, 0 ], closed: [ 0, 0 ], open: [ false, true ]
      )
      expect(described_class.new(admin).cumulative[:totals]).to eq(reported: 0, closed: 0, likely_closed: 0, open: 0)
    end
  end

  it "counts closed threads at their confirmation month" do
    travel_to Time.zone.local(2023, 6, 10) do
      bt = facts(reported_at: Time.zone.local(2023, 2, 3))
      create(:bug_state, topic_id: bt.topic_id, verdict: "likely_not_a_bug", human: true, endorsement_count: 1)
      create(:wiki_edit, topic_id: bt.topic_id, kind: "agree", created_at: Time.zone.local(2023, 4, 20))
      facts(reported_at: Time.zone.local(2023, 3, 3), fixed_at: Time.zone.local(2023, 5, 1))
      lc = facts(reported_at: Time.zone.local(2023, 3, 9))
      create(:bug_state, topic_id: lc.topic_id, verdict: "already_fixed")
      facts(reported_at: Time.zone.local(2023, 4, 1))
      info = facts(reported_at: Time.zone.local(2023, 6, 1))
      create(:bug_state, topic_id: info.topic_id, verdict: "needs_info", endorsement_count: 2)

      t = described_class.new(admin)
      expect(t.monthly).to include(reported: [ 1, 2, 1, 0, 1 ], closed: [ 0, 0, 1, 1, 0 ])
      c = t.cumulative
      expect(c[:categories]).to eq(%w[2023-02 2023-03 2023-04 2023-05 2023-06])
      expect(c[:closed]).to eq([ 0, 0, 1, 2, 2 ])
      expect(c[:likely_closed]).to eq([ 1, 2, 1, 1, 1 ])
      expect(c[:open]).to eq([ 0, 1, 2, 1, 2 ])
      expect(c[:totals]).to eq(reported: 5, closed: 2, likely_closed: 1, open: 2)
      expect(c[:totals][:reported]).to eq(c[:totals].values_at(:closed, :likely_closed, :open).sum)
    end
  end

  it "keeps the confirmation month when another thread links it later" do
    bt = travel_to(Time.zone.local(2023, 3, 3)) { facts(reported_at: Time.zone.local(2023, 2, 3)) }
    create(:bug_state, topic_id: bt.topic_id, verdict: "likely_not_a_bug")
    travel_to(Time.zone.local(2023, 3, 10)) { Bugs::Log.record!(topic_id: bt.topic_id, kind: "agree", user: create(:user)) }
    travel_to(Time.zone.local(2023, 5, 10)) do
      Bugs::Log.record!(topic_id: bt.topic_id, kind: "link_add", user: create(:user), endorses: false, diff: { "other_topic_id" => 1 })
    end
    travel_to Time.zone.local(2023, 6, 1) do
      t = described_class.new(admin)
      expect(t.monthly[:closed]).to eq([ 0, 1, 0, 0, 0 ])
      expect(t.cumulative[:totals]).to include(closed: 1, likely_closed: 0)
    end
  end

  it "never counts a fix before the report month" do
    travel_to Time.zone.local(2023, 4, 2) do
      facts(reported_at: Time.zone.local(2023, 3, 3), fixed_at: Time.zone.local(2023, 1, 1))
      t = described_class.new(admin)
      expect(t.monthly[:closed]).to eq([ 0, 1, 0 ])
      expect(t.cumulative[:open]).to eq([ 0, 0, 0 ])
    end
  end

  it "time_to_fix covers all fixed threads since SINCE and hides held ones from members" do
    travel_to Time.zone.local(2024, 6, 1) do
      facts(reported_at: Time.zone.local(2023, 3, 10), fixed_at: Time.zone.local(2023, 3, 1))
      facts(reported_at: Time.zone.local(2023, 3, 10), fixed_at: Time.zone.local(2023, 3, 12))
      facts(reported_at: Time.zone.local(2023, 3, 10), fixed_at: Time.zone.local(2024, 5, 1))
      facts(reported_at: Time.zone.local(2023, 3, 10))
      facts(reported_at: Time.zone.local(2022, 3, 10), fixed_at: Time.zone.local(2022, 3, 12))
      held = facts(reported_at: Time.zone.local(2023, 5, 1), fixed_at: Time.zone.local(2023, 5, 20))
      create(:bug_state, topic_id: held.topic_id)
      create(:triage_hold, topic_id: held.topic_id)

      member = described_class.new(Bugs::Visibility.new(create(:user))).time_to_fix
      expect(member).to eq([ [ "before", 1 ], [ "1w", 1 ], [ "1m", 0 ], [ "3m", 0 ], [ "1y", 0 ], [ "older", 1 ] ])
      expect(described_class.new(admin).time_to_fix.to_h["1m"]).to eq(1)
    end
  end

  it "time_to_fix works empty" do
    expect(described_class.new(admin).time_to_fix).to eq(Bugs::Dashboard::FIX.keys.map { |k| [ k, 0 ] })
  end
end
