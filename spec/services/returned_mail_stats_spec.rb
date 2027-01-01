require "rails_helper"

RSpec.describe "Statistics after mail corrections" do
  let(:old) { Time.utc(2023, 12, 31, 23, 55) }
  let(:date) { old + 15.minutes }

  it "rebuilds both closed cycles and keeps newer work queued during an overlapping build" do
    (16..20).each do |major|
      create(:release_tag, name: "REL_#{major}_BETA1", released_at: Time.utc(2007 + major, 1, 1))
    end
    msg = create(:message, created_at: old)
    FeatureStats::Facts.rebuild!("pg17")
    expect(FeatureThreadCycle.find_by!(cycle: "pg17").first_message_at).to eq(old)
    msg.update_columns(created_at: date)
    Outgoing::Correction.refresh!(msg, old)
    MailStatsRefresh.schedule(old, date)
    expect(MailStatsRefresh.where(name: "pg17").count).to eq(2)
    built = []
    allow(FeatureStats::Facts).to receive(:rebuild!).and_wrap_original do |original, cycle|
      built << cycle.key
      original.call(cycle)
      MailStatsRefresh.schedule(old, date) if cycle.key == "pg17" && built.count("pg17") == 1
    end
    FeatureFactsJob.perform_now
    expect(FeatureThreadCycle.where(cycle: "pg17")).to be_empty
    expect(FeatureThreadCycle.find_by!(cycle: "pg18").first_message_at).to eq(date)
    FeatureFactsJob.perform_now
    FeatureFactsJob.perform_now
    expect(built.count("pg17")).to eq(2)
    expect(built.count("pg18")).to eq(2)
  end

  it "invalidates per-person and closed periods even when a stale fill finishes later" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    periods = [ old, date ].map { |time| Stats::Period::Year.new(time.year) }
    periods.each { |p| Stats::Cache.fetch(p, :person, id: 5) { :old } }
    Stats::Cache.fetch_trend(:year) { :old }
    Stats::Cache.fetch_lists(:volume, [ 5 ]) { :old }
    Stats::Cache.fetch(periods.first, :overview) do
      Stats::Cache.invalidate!
      :stale
    end
    expect(Stats::Cache.fetch(periods.first, :overview) { :new }).to eq(:new)
    periods.each { |p| expect(Stats::Cache.fetch(p, :person, id: 5) { :new }).to eq(:new) }
    expect(Stats::Cache.fetch_trend(:year) { :new }).to eq(:new)
    expect(Stats::Cache.fetch_lists(:volume, [ 5 ]) { :new }).to eq(:new)
  end
end
