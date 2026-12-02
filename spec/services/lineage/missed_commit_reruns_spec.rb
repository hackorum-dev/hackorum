require "rails_helper"

RSpec.describe Lineage::MissedCommitReruns do
  def lineage_run(first_at:, story: "Two versions, still in review.", **attrs)
    topic = create(:topic)
    create(:message, topic: topic, created_at: first_at, is_patch_submission: true)
    create(:message, topic: topic, created_at: first_at + 1.day, is_patch_submission: true)
    create(:patchset_run, topic: topic, mode: "lineage", story: story, created_at: 1.day.ago, **attrs)
  end

  def picked = described_class.candidates.map { |run, reason| [ run.id, reason ] }

  it "picks lineage runs on threads from before the cutoff" do
    run = lineage_run(first_at: Time.zone.parse("2018-03-01"))
    lineage_run(first_at: Time.zone.parse("2022-03-01"))
    expect(picked).to eq([ [ run.id, "before_cutoff" ] ])
  end

  it "picks recent lineage runs whose story says a patch landed" do
    landed = [
      "Tom Lane reported that he had pushed the change [msg:1].",
      "Noah Misch's post-commit review found a leak.",
      "Masahiko announced an intention to push.",
      "The fix landed as [commit:#{'a' * 40}]."
    ].map { |s| lineage_run(first_at: Time.zone.parse("2023-01-01"), story: s) }
    [
      "The thread ended without a committed version.",
      "Baohong Min has committed to removing the sleep change.",
      "Filters were pushed down to the remote server."
    ].each { |s| lineage_run(first_at: Time.zone.parse("2023-01-01"), story: s) }

    expect(picked).to match_array(landed.map { |r| [ r.id, "landed" ] })
  end

  it "skips runs that are not the newest, not lineage, or already requested" do
    superseded = lineage_run(first_at: Time.zone.parse("2018-03-01"))
    create(:patchset_run, topic: superseded.topic, mode: "full", created_at: 1.hour.ago)
    lineage_run(first_at: Time.zone.parse("2018-03-01"), mode: "full")
    lineage_run(first_at: Time.zone.parse("2018-03-01"), rerun_requested_at: 1.hour.ago)
    lineage_run(first_at: Time.zone.parse("2018-03-01"), status: "failed")

    expect(picked).to eq([])
  end

  it "ignores a queued run behind the newest one" do
    run = lineage_run(first_at: Time.zone.parse("2018-03-01"))
    create(:patchset_run, topic: run.topic, status: "queued", created_at: 1.hour.ago)
    expect(picked).to eq([ [ run.id, "before_cutoff" ] ])
  end

  it "requests a rerun" do
    run = lineage_run(first_at: Time.zone.parse("2018-03-01"))
    expect(described_class.request!([ run ])).to eq(1)
    expect(run.reload.rerun_requested_at).to be_present
    expect(Lineage::Queue.phase_scope("full").to_a).to eq([ run.topic ])
  end
end
