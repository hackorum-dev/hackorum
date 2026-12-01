require "rails_helper"

RSpec.describe TriageRun do
  it "knows the current and the public run of a topic" do
    topic = create(:topic)
    old = create(:triage_run, topic:, status: "done", created_at: 3.days.ago)
    held = create(:triage_run, topic:, status: "done", held: "security", created_at: 1.day.ago)
    create(:triage_run, topic:, status: "failed")
    expect(described_class.current(topic.id)).to eq(held)
    expect(described_class.public_current(topic.id)).to eq(old)
    held.update!(released_at: Time.current)
    expect(described_class.public_current(topic.id)).to eq(held)
  end

  it "deletes files, checks and commits with the run" do
    run = create(:triage_run)
    create(:triage_file, triage_run: run)
    create(:triage_check, triage_run: run, topic: run.topic)
    create(:triage_commit, triage_run: run, topic: run.topic)
    expect { run.destroy! }.to change(TriageFile, :count).by(-1).and change(TriageCheck, :count).by(-1).and change(TriageCommit, :count).by(-1)
  end
end
