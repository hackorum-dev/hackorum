require "rails_helper"
require "rake"

RSpec.describe "triage:requeue_failed" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
  end

  let(:task) { Rake::Task["triage:requeue_failed"] }

  before { task.reenable }

  it "passes the topic and the failure kind, and prints the count" do
    refused = create(:topic)
    agent = create(:topic)
    create(:triage_run, topic: refused, status: "failed", failure_kind: "refused")
    create(:triage_run, topic: agent, status: "failed", failure_kind: "agent")

    expect { task.invoke("", "refused") }.to output("1\n").to_stdout
    expect(TriageRun.where(topic: agent).count).to eq(1)
    expect(TriageRequest.open.pluck(:topic_id)).to eq([ refused.id ])
    task.reenable
    expect { task.invoke(agent.id.to_s) }.to output("1\n").to_stdout
    expect(TriageRun.count).to eq(0)
  end
end
