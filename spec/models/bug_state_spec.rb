require "rails_helper"

RSpec.describe BugState do
  describe ".review_state" do
    let!(:unreviewed) { create(:bug_state, human: false, endorsement_count: 0) }
    let!(:once) { create(:bug_state, human: true, endorsement_count: 1) }
    let!(:reviewed) { create(:bug_state, human: true, endorsement_count: 2) }
    let!(:stale) { create(:bug_state, human: true, endorsement_count: 0) }

    it "selects each state" do
      expect(described_class.review_state("unreviewed")).to contain_exactly(unreviewed)
      expect(described_class.review_state("once")).to contain_exactly(once)
      expect(described_class.review_state("reviewed")).to contain_exactly(reviewed)
      expect(described_class.review_state("stale")).to contain_exactly(stale)
    end

    it "names the state of a record" do
      expect([ unreviewed, once, reviewed, stale ].map(&:review_state)).to eq(%w[unreviewed once reviewed stale])
    end
  end

  describe ".llm_not_a_bug" do
    it "matches by seed run verdict" do
      run = create(:triage_run, verdict: "likely_not_a_bug")
      state = create(:bug_state, topic: run.topic, triage_run: run)
      other = create(:bug_state)
      expect(described_class.llm_not_a_bug).to contain_exactly(state)
      expect(described_class.llm_not_a_bug).not_to include(other)
    end

    it "matches by the latest done classification" do
      state = create(:bug_state)
      create(:classification_run, topic: state.topic, not_a_bug: true, created_at: 2.days.ago)
      create(:classification_run, topic: state.topic, not_a_bug: false, created_at: 1.day.ago)
      flagged = create(:bug_state)
      create(:classification_run, topic: flagged.topic, not_a_bug: false, created_at: 2.days.ago)
      create(:classification_run, topic: flagged.topic, not_a_bug: true, created_at: 1.day.ago)
      failed = create(:bug_state)
      create(:classification_run, topic: failed.topic, not_a_bug: true, status: "failed")
      expect(described_class.llm_not_a_bug).to contain_exactly(flagged)
    end
  end

  describe ".human_not_a_bug" do
    it "needs human" do
      human = create(:bug_state, verdict: "likely_not_a_bug", human: true, impact: nil, effect: nil)
      create(:bug_state, verdict: "likely_not_a_bug", human: false, impact: nil, effect: nil)
      expect(described_class.human_not_a_bug).to contain_exactly(human)
    end
  end

  it "validates verdict" do
    expect(build(:bug_state, verdict: "bogus")).not_to be_valid
  end
end
