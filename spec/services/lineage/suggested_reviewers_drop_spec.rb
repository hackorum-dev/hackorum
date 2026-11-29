require "rails_helper"

RSpec.describe Lineage::SuggestedReviewersDrop do
  let(:commit) { create(:commit) }
  let(:trailer_row) { { "reviewer" => "Alice", "coverage" => "final", "reviewed_message_ids" => [], "source" => "trailer" } }

  def llm_row(name) = { "reviewer" => name, "coverage" => "earlier", "reviewed_message_ids" => [], "source" => "llm", "confidence" => 0.9 }

  def judged(mode:, reviews:)
    entry = { "sha" => commit.sha, "verdict" => "as_is", "suggested_reviews" => [ { "reviewer" => "Bob" } ] }
    run = create(:patchset_run, mode: mode, raw_result: { "verdicts" => [ entry ], "extra_commits" => [],
                                                          "update" => { "verdicts" => [ entry.dup ] } })
    create(:commit_verdict, patchset_run: run, commit: commit, reviews: reviews,
                            reviewers_final: 1, reviewers_earlier: reviews.size - 1)
  end

  it "drops suggestions from verdicts, credits and raw results, outside full runs" do
    v = judged(mode: "trailer", reviews: [ trailer_row, llm_row("Bob") ])
    kept = judged(mode: "full", reviews: [ llm_row("Carol") ])
    create(:commit_person, commit: commit, role: "reviewer", source: "llm", raw_name: "Bob", topic: v.topic)
    create(:commit_person, commit: commit, role: "reviewer", source: "llm", raw_name: "Carol", topic: kept.topic)
    author = create(:commit_person, commit: commit, role: "author", source: "llm", raw_name: "Dan", topic: v.topic)

    expect(described_class.new.plan).to include(verdicts: 1, entries: 1, credits: 1, runs: 1)
    described_class.new.apply!

    expect(v.reload.reviews).to eq([ trailer_row ])
    expect(v).to have_attributes(reviewers_final: 1, reviewers_earlier: 0)
    raw = v.patchset_run.reload.raw_result
    expect([ raw["verdicts"].first, raw["update"]["verdicts"].first ]).to all(satisfy { |e| !e.key?("suggested_reviews") })
    expect(CommitPerson.where(role: "reviewer", source: "llm").pluck(:raw_name)).to eq([ "Carol" ])
    expect(author.reload).to be_present
    expect(kept.reload.reviews.size).to eq(1)
    expect(kept.patchset_run.reload.raw_result["verdicts"].first).to have_key("suggested_reviews")
    expect(described_class.new.plan).to include(verdicts: 0, entries: 0, credits: 0, runs: 0)
  end

  it "mirrors the committer once a suggestion with their name is gone" do
    v = judged(mode: "trailer", reviews: [ llm_row("Neil Conway") ])
    create(:commit_person, commit: commit, role: "reviewer", source: "committer", raw_name: "Neil Conway")

    described_class.new.apply!

    expect(v.reload.reviews).to eq([ { "reviewer" => "Neil Conway", "reviewed_message_ids" => [], "coverage" => "final",
                                       "note" => Lineage::CommitterReviews::NOTE, "source" => "committer" } ])
    expect(v.reviewers_final).to eq(1)
  end
end
