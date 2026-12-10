require "rails_helper"

RSpec.describe FeatureFactsJob do
  it "rebuilds the current, previous and last90 cycles" do
    create(:release_tag, name: "REL_18_BETA1", released_at: Time.utc(2025, 5, 1))
    create(:release_tag, name: "REL_19_BETA1", released_at: Time.utc(2026, 5, 1))
    keys = []
    allow(FeatureStats::Facts).to receive(:rebuild!) { |cycle| keys << cycle.key }
    described_class.perform_now
    expect(keys).to eq(%w[pg20 pg19 last90])
  end

  it "takes an advisory lock per rebuild" do
    cycle = FeatureStats::Cycles.last90
    sql = []
    sub = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, p| sql << p[:sql] }
    FeatureStats::Facts.rebuild!(cycle)
    ActiveSupport::Notifications.unsubscribe(sub)
    expect(sql.grep(/pg_advisory_xact_lock/).size).to eq(1)
  end
end
