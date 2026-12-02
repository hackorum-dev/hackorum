require "rails_helper"
require "rake"

RSpec.describe Triage::Dismissals do
  let(:admin) { create(:user, admin: true, username: "adm") }

  describe ".dismiss_link!" do
    let!(:link) { create(:triage_link) }
    let(:a) { link.topic_id }
    let(:b) { link.other_topic_id }

    it "deletes the link and records the dismissal" do
      expect(described_class.dismiss_link!(b, a, by: admin, reason: "wrong")).to be(true)
      expect(TriageLink.count).to eq(0)
      d = TriageDismissal.last
      expect([ d.topic_id, d.other_topic_id, d.dismissed_by_id, d.reason ]).to eq([ a, b, admin.id, "wrong" ])
    end

    it "refuses a self pair" do
      expect { described_class.dismiss_link!(a, a, by: admin) }.to raise_error(ArgumentError)
    end

    it "is idempotent" do
      described_class.dismiss_link!(a, b, by: admin)
      expect(described_class.dismiss_link!(a, b, by: admin)).to be(false)
      expect(TriageDismissal.count).to eq(1)
    end

    it "keeps upsert_pair! from re-creating the pair in either order" do
      described_class.dismiss_link!(a, b, by: admin)
      expect(TriageLink.upsert_pair!(a, b, evidence: "same_fix", source: "server")).to be_nil
      expect(TriageLink.upsert_pair!(b, a, evidence: "same_fix", source: "server")).to be_nil
      expect(TriageLink.count).to eq(0)
    end

    it "keeps Links.sync! from re-creating it on a later run" do
      described_class.dismiss_link!(a, b, by: admin)
      run = create(:triage_run, topic: Topic.find(a))
      create(:triage_run, topic: Topic.find(b))
      result = triage_result("same_as" => [ { "topic_id" => b, "evidence" => "judged", "reason" => "x" } ])
      expect(Triage::Links.sync!(run, result: result, test_topic_id: nil)).to eq([])
      expect(TriageLink.count).to eq(0)
    end
  end

  describe ".remove_commit_link!" do
    let(:topic) { create(:topic) }
    let(:commit) { create(:commit, sha: "1" * 40) }

    it "removes a triage link, records it and refreshes the count" do
      CommitTopic.create!(commit: commit, topic: topic, source: "triage", confidence: 1.0)
      Topic.refresh_commit_aggregates!([ topic.id ])
      expect(described_class.remove_commit_link!(topic, commit, by: admin, reason: "no")).to be(true)
      expect(CommitTopic.count).to eq(0)
      expect(topic.reload.commit_count).to eq(0)
      expect(TriageDismissal.commit_dismissed?(topic.id, commit.id)).to be(true)
    end

    it "never removes a trailer link" do
      CommitTopic.create!(commit: commit, topic: topic, source: "trailer", confidence: 1.0)
      expect(described_class.remove_commit_link!(topic, commit, by: admin)).to be(false)
      expect(CommitTopic.count).to eq(1)
      expect(TriageDismissal.count).to eq(0)
    end

    it "returns false when there is no link" do
      expect(described_class.remove_commit_link!(topic, commit, by: admin)).to be(false)
    end

    it "is not re-linked by the publisher on a later run" do
      Triage::Setup.call!
      run = create(:triage_run, topic: topic, verdict: "already_fixed", repro_status: "reproduced",
                                result: triage_result("verdict" => "already_fixed", "impact" => nil))
      create(:triage_commit, triage_run: run, topic: topic, sha: commit.sha, commit: commit, found_by: "bisect")
      Triage::Publisher.call(run)
      expect(CommitTopic.count).to eq(1)
      described_class.remove_commit_link!(topic, commit, by: admin)
      Triage::Publisher.call(run)
      expect(CommitTopic.count).to eq(0)
    end
  end

  describe "table constraints" do
    it "refuses both or neither target" do
      t = create(:topic)
      both = TriageDismissal.new(topic: t, other_topic: create(:topic), commit: create(:commit))
      neither = TriageDismissal.new(topic: t)
      expect(both).not_to be_valid
      expect(neither).not_to be_valid
      expect { both.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid)
      expect { neither.save!(validate: false) }.to raise_error(ActiveRecord::StatementInvalid)
    end

    it "is unique per target" do
      d = create(:triage_dismissal)
      expect { TriageDismissal.new(topic_id: d.topic_id, commit_id: d.commit_id).save!(validate: false) }
        .to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe "rake triage:unlink" do
    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("triage:unlink")
      Rake::Task["triage:unlink"].reenable
    end

    def unlink(a, b)
      Rake::Task["triage:unlink"].reenable
      Rake::Task["triage:unlink"].invoke(a.to_s, b.to_s)
    end

    it "records a dismissal by the given admin" do
      link = create(:triage_link)
      ENV["ADMIN"] = admin.username
      expect { unlink(link.topic_id, link.other_topic_id) }.to output("unlinked\n").to_stdout
      expect(TriageLink.count).to eq(0)
      expect(TriageDismissal.last.dismissed_by_id).to eq(admin.id)
    ensure
      ENV.delete("ADMIN")
    end

    it "unlinks the threads merged topics went into" do
      target, other = create_list(:topic, 2)
      merged = create(:topic, merged_into_topic: target)
      TriageLink.upsert_pair!(target.id, other.id, evidence: "judged", source: "agent")
      expect { unlink(merged.id, other.id) }.to output("unlinked\n").to_stdout
      expect(TriageLink.count).to eq(0)
      expect(TriageDismissal.link_dismissed?(target.id, other.id)).to be(true)
      expect(TriageDismissal.where(topic_id: merged.id).or(TriageDismissal.where(other_topic_id: merged.id))).to be_empty
    end

    it "says when there was no link to remove" do
      a, b = create_list(:topic, 2)
      expect { unlink(a.id, b.id) }.to output("no link, dismissal recorded\n").to_stdout
      expect(TriageDismissal.link_dismissed?(a.id, b.id)).to be(true)
      expect { unlink(b.id, a.id) }.to output("no link, already dismissed\n").to_stdout
      expect(TriageDismissal.count).to eq(1)
    end
  end
end
