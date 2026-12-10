require "rails_helper"

RSpec.describe AgenticReviews::Submit do
  let(:user) { create(:user, admin: true) }
  let(:reviewer) { create(:agentic_reviewer, user: user, category_colors: { "bug" => "red", "nit" => "gray", "risky" => "orange" }) }
  let!(:message) { create(:message, is_patch_submission: true, message_id: "<abc@example.org>") }
  let(:payload) do
    {
      "rfc_message_id" => "abc@example.org",
      "url" => "https://example.org/r/1",
      "verdict" => "Needs work",
      "verdict_color" => "orange",
      "counts" => { "bug" => 2, "nit" => 1 },
      "findings" => [
        { "id" => "F1", "category" => "bug", "text" => "one" },
        { "id" => "F2", "category" => "bug", "text" => "two", "url" => "https://example.org/f2" },
        { "id" => "F3", "category" => "nit", "text" => "three" }
      ]
    }
  end

  def submit(overrides = {}, r = reviewer)
    described_class.call(reviewer: r, payload: payload.merge(overrides))
  end

  it "creates a review" do
    result = submit
    expect(result.created).to be true
    review = result.review
    expect(review.message).to eq(message)
    expect(review.counts).to eq([
      { "category" => "bug", "count" => 2, "color" => "red" },
      { "category" => "nit", "count" => 1, "color" => "gray" }
    ])
    expect(review.color).to eq("red")
    expect(review.findings.map(&:position)).to eq([ 0, 1, 2 ])
    expect(review.findings.map(&:status).uniq).to eq([ "open" ])
    expect(review.findings.first.color).to eq("red")
    expect(review.findings.second.url).to eq("https://example.org/f2")
    expect(review.reviewed_at).to be_within(5.seconds).of(Time.current)
  end

  it "finds the message by bracketed id too" do
    expect(submit("rfc_message_id" => "<abc@example.org>").review.message).to eq(message)
  end

  it "replaces an existing review" do
    first = submit.review
    submitted = first.reload.submitted_at
    result = submit("findings" => [ { "id" => "F9", "category" => "nit", "text" => "x" } ], "counts" => {})
    expect(result.created).to be false
    expect(result.review.id).to eq(first.id)
    expect(result.review.submitted_at).to eq(submitted)
    expect(result.review.edited_at).to be_present
    expect(result.review.findings.reload.map(&:fid)).to eq([ "F9" ])
    expect(AgenticReviewFinding.where(agentic_review_id: first.id).count).to eq(1)
    expect(result.review.color).to eq("orange")
  end

  it "stores finding status" do
    r = submit("findings" => [ { "id" => "F1", "category" => "bug", "text" => "x", "status" => "fixed" } ]).review
    expect(r.findings.first.status).to eq("fixed")
  end

  it "uses given reviewed_at" do
    r = submit("reviewed_at" => "2026-01-02T03:04:05Z").review
    expect(r.reviewed_at).to eq(Time.utc(2026, 1, 2, 3, 4, 5))
  end

  it "accepts empty counts and no verdict as green" do
    r = described_class.call(reviewer: reviewer, payload: { "rfc_message_id" => "abc@example.org", "url" => "https://x.org", "counts" => {} }).review
    expect(r.color).to eq("green")
  end

  it "lists all unknown categories sorted" do
    expect { submit("counts" => { "weird" => 1 }, "findings" => [ { "category" => "risky2", "text" => "x" } ]) }
      .to raise_error(AgenticReviews::Submit::UnknownCategory, /risky2, weird/)
  end

  it "rejects unknown category in findings only" do
    expect { submit("findings" => [ { "category" => "weird", "text" => "x" } ]) }
      .to raise_error(AgenticReviews::Submit::UnknownCategory, /weird/)
  end

  it "rejects non patchset messages" do
    create(:message, is_patch_submission: false, message_id: "<np@example.org>")
    expect { submit("rfc_message_id" => "np@example.org") }.to raise_error(AgenticReviews::Submit::NotAPatchset)
  end

  it "rejects unknown messages" do
    expect { submit("rfc_message_id" => "nope@example.org") }.to raise_error(AgenticReviews::Submit::MessageNotFound)
  end

  describe "hidden review" do
    it "refuses submit and delete without changes" do
      review = submit.review
      review.update!(hidden_at: Time.current)
      expect { submit("url" => "https://example.org/other") }.to raise_error(AgenticReviews::Submit::HiddenByAdmin)
      expect { described_class.delete(reviewer: reviewer, rfc_message_id: "abc@example.org") }.to raise_error(AgenticReviews::Submit::HiddenByAdmin)
      expect(review.reload.url).to eq("https://example.org/r/1")
      expect(review.findings.count).to eq(3)
    end
  end

  describe "reviewer state" do
    it "refuses disabled reviewers" do
      reviewer.update!(disabled_at: Time.current)
      expect { submit }.to raise_error(AgenticReviews::Submit::ReviewerDisabled)
    end

    it "refuses delete by a disabled reviewer" do
      submit
      reviewer.update!(disabled_at: Time.current)
      expect { described_class.delete(reviewer: reviewer, rfc_message_id: "abc@example.org") }
        .to raise_error(AgenticReviews::Submit::ReviewerDisabled)
      expect(AgenticReview.count).to eq(1)
    end

    it "refuses owners without the feature" do
      plain = create(:agentic_reviewer, user: create(:user), category_colors: { "bug" => "red" })
      expect { submit({ "counts" => {}, "findings" => [] }, plain) }.to raise_error(AgenticReviews::Submit::ReviewerDisabled)
    end
  end

  describe "delete" do
    it "deletes existing" do
      submit
      expect(described_class.delete(reviewer: reviewer, rfc_message_id: "abc@example.org")).to be true
      expect(AgenticReview.count).to eq(0)
      expect(AgenticReviewFinding.count).to eq(0)
    end

    it "returns false when none" do
      expect(described_class.delete(reviewer: reviewer, rfc_message_id: "abc@example.org")).to be false
    end
  end

  describe "validation" do
    {
      "ftp url" => { "url" => "ftp://x" },
      "long verdict" => { "verdict" => "a" * 41 },
      "multiline verdict" => { "verdict" => "a\nb" },
      "missing url" => { "url" => nil },
      "long finding text" => { "findings" => [ { "category" => "bug", "text" => "a" * 501 } ] },
      "multiline finding text" => { "findings" => [ { "category" => "bug", "text" => "a\nb" } ] },
      "too many findings" => { "findings" => Array.new(301) { |i| { "id" => "F#{i}", "category" => "bug", "text" => "x" } } },
      "duplicate fid" => { "findings" => [ { "id" => "A", "category" => "bug", "text" => "x" }, { "id" => "A", "category" => "bug", "text" => "y" } ] },
      "bad fid" => { "findings" => [ { "id" => "a b", "category" => "bug", "text" => "x" } ] },
      "negative count" => { "counts" => { "bug" => -1 } },
      "float count" => { "counts" => { "bug" => 1.5 } },
      "counts array" => { "counts" => [] },
      "missing counts" => { "counts" => nil },
      "bad verdict color" => { "verdict_color" => "blue" },
      "bad status" => { "findings" => [ { "category" => "bug", "text" => "x", "status" => "wat" } ] },
      "future reviewed_at" => { "reviewed_at" => 1.day.from_now.iso8601 },
      "garbage reviewed_at" => { "reviewed_at" => "yesterday-ish" },
      "unknown key" => { "bogus" => 1 },
      "fid instead of id" => { "findings" => [ { "fid" => "F1", "category" => "bug", "text" => "x" } ] },
      "missing rfc_message_id" => { "rfc_message_id" => nil },
      "numeric rfc_message_id" => { "rfc_message_id" => 12 },
      "unknown finding key" => { "findings" => [ { "category" => "bug", "text" => "x", "bogus" => 1 } ] },
      "bad finding url" => { "findings" => [ { "category" => "bug", "text" => "x", "url" => "javascript:alert(1)" } ] }
    }.each do |name, override|
      it "rejects #{name}" do
        expect { submit(override) }.to raise_error(AgenticReviews::Submit::Invalid)
      end
    end

    it "rejects non-hash payload" do
      expect { described_class.call(reviewer: reviewer, payload: []) }.to raise_error(AgenticReviews::Submit::Invalid)
    end
  end
end
