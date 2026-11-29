require "rails_helper"

RSpec.describe Lineage::CoAuthorRecheck do
  let(:known) { [ "erik wienhold", "tom lane", "dilip kumar", "amit langote", "jim jones", "peter smith" ].to_set }

  def names(body) = described_class.new.credited_names(body, known)

  it "reads the names of a credit line" do
    expect(names("Fix it.\n\nErik Wienhold and Tom Lane, per report from X.\n\nDiscussion: https://postgr.es/m/x\n"))
      .to eq([ "Erik Wienhold", "Tom Lane" ])
    expect(names("Fix.\n\nDilip Kumar and Amit Langote, with some kibitzing by me\n")).to eq([ "Dilip Kumar", "Amit Langote" ])
    expect(names("Fix. Patch by Jim Jones and me; reviewed by Peter Smith.\n")).to eq([ "Jim Jones", "me" ])
  end

  it "skips single authors and lines with unknown words" do
    expect(names("Fix.\n\nJim Jones, reviewed by Peter Smith and myself\n")).to eq([])
    expect(names("Fix.\n\nSome cleanup and Tom Lane\n")).to eq([])
    expect(names("Fix.\n\nReviewed-by: Jim Jones,\nPeter Smith, Tom Lane\n")).to eq([])
  end

  it "opens a recheck for a current verdict without trailer authors" do
    topic = create(:topic)
    tom = create(:alias, name: "Tom Lane")
    erik = create(:alias, name: "Erik Wienhold")
    [ tom, erik ].each { |a| create(:message, topic: topic, sender_alias: a) }
    commit = create(:commit, committer_name: "Tom Lane", body: "Fix.\n\nErik Wienhold and Tom Lane\n")
    authored = create(:commit, body: commit.body)
    create(:commit_person, commit: authored, role: "author", source: "parsed")
    run = create(:patchset_run, topic: topic, status: "done")
    [ commit, authored ].each { |c| create(:commit_verdict, patchset_run: run, topic: topic, commit: c, verdict: "as_is") }

    expect(described_class.new.plan).to include(commits: 1, topics: 1)
    expect(described_class.new.apply!).to eq(1)
    expect(LineageRecheck.open.pluck(:topic_id, :commit_id)).to eq([ [ topic.id, commit.id ] ])
    expect(described_class.new.apply!).to eq(0)
  end
end
