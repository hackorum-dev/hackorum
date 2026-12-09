require "rails_helper"

RSpec.describe Bugs::Suggestions do
  let(:member) { Bugs::Visibility.new(create(:user)) }

  it "suggestions skip unusable threads" do
    state = seeded
    good, held, untriaged, linked, dismissed = seeded.topic, seeded.topic, create(:topic), seeded.topic, seeded.topic
    create(:triage_hold, topic: held)
    merged = create(:topic).tap { |t| t.update!(merged_into_topic: good) }
    TriageLink.upsert_pair!(state.topic_id, linked.id, evidence: "judged", source: "agent")
    TriageDismissal.create!(topic_id: [ state.topic_id, dismissed.id ].min, other_topic_id: [ state.topic_id, dismissed.id ].max)
    related = [ good, held, untriaged, linked, dismissed, merged ].map { |t| { "topic_id" => t.id, "relation" => "same_area", "evidence" => "e" } }
    state.triage_run.update!(result: triage_result("related" => related))
    expect(described_class.for(state.topic, member).map { |s| s[:topic] }).to eq([ good ])
  end

  it "takes related and same_as entries in result order, once per thread" do
    state = seeded
    a, b = seeded.topic, seeded.topic
    state.triage_run.update!(result: triage_result(
      "related" => [ { "topic_id" => a.id, "relation" => "has_fix", "evidence" => "patch there" },
                     { "topic_id" => state.topic_id, "relation" => "duplicate", "evidence" => "self" } ],
      "same_as" => [ { "topic_id" => b.id, "evidence" => "judged", "reason" => "same crash" },
                     { "topic_id" => a.id, "evidence" => "judged", "reason" => "again" } ]
    ))
    expect(described_class.for(state.topic, member)).to eq([
      { topic: a, relation: "has_fix", evidence: "patch there" },
      { topic: b, relation: "same bug", evidence: "same crash" }
    ])
  end

  it "shows held threads to admins only" do
    state = seeded
    held = seeded.topic.tap { |t| create(:triage_hold, topic: t) }
    state.triage_run.update!(result: triage_result("related" => [ { "topic_id" => held.id, "relation" => "same_area", "evidence" => "e" } ]))
    expect(described_class.for(state.topic, member)).to eq([])
    expect(described_class.for(state.topic, Bugs::Visibility.new(create(:user, admin: true))).map { |s| s[:topic] }).to eq([ held ])
  end

  it "is empty without a state or a run" do
    expect(described_class.for(create(:topic), member)).to eq([])
    expect(described_class.for(create(:bug_state, triage_run: nil).topic, member)).to eq([])
  end
end
