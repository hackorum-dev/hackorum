require "rails_helper"

RSpec.describe Bugs::Values do
  it "sorts versions" do
    expect(described_class.sort_versions(%w[master 9.6 17 10 16])).to eq(%w[9.6 10 16 17 master])
  end

  it "reads values from a run" do
    run = create(:triage_run, verdict: "confirmed_bug", impact: "high",
                 result: triage_result("affected_versions" => %w[master 17]))
    expect(described_class.from_run(run))
      .to eq("verdict" => "confirmed_bug", "impact" => "high", "effect" => "crash", "affected_versions" => %w[17 master])
  end

  it "drops versions the sandbox never built" do
    run = create(:triage_run, verdict: "confirmed_bug", impact: "high",
                 result: triage_result("affected_versions" => %w[14 15 master]))
    create(:triage_check, triage_run: run, version: "15")
    create(:triage_check, triage_run: run, version: "master")
    create(:triage_check, triage_run: run, version: "14", custom: true)
    expect(described_class.from_run(run)["affected_versions"]).to eq(%w[15 master])
  end

  describe ".text_from_run" do
    it "joins rationale, production effect and reach" do
      run = create(:triage_run, result: triage_result("summary" => "It crashes.",
        "impact" => { "rationale" => "Easy to hit.", "production_effect" => "Server restarts.", "reach" => "ordinary_users" }))
      expect(described_class.text_from_run(run))
        .to eq("summary" => "It crashes.", "impact_note" => "Easy to hit. Server restarts. Reach: ordinary users.")
    end

    it "cleans line endings and padding" do
      run = create(:triage_run, result: triage_result("summary" => "  a\r\nb\rc \n", "impact" => { "rationale" => " x\r\ny " }))
      expect(described_class.text_from_run(run)).to eq("summary" => "a\nb\nc", "impact_note" => "x\ny")
    end

    it "skips blank parts, nil without impact" do
      run = create(:triage_run, result: triage_result("impact" => { "rationale" => "", "production_effect" => "Restarts.", "reach" => nil }))
      expect(described_class.text_from_run(run)["impact_note"]).to eq("Restarts.")
      run = create(:triage_run, result: triage_result("summary" => "x", "impact" => nil))
      expect(described_class.text_from_run(run)).to eq("summary" => "x", "impact_note" => nil)
    end
  end

  it "lists version options" do
    create(:bug_state, affected_versions: %w[17 master])
    create(:bug_state, affected_versions: %w[9.6 17])
    expect(described_class.version_options).to eq(%w[9.6 17 master])
  end

  describe ".normalize" do
    it "drops impact and effect unless confirmed, dedupes versions" do
      expect(described_class.normalize("verdict" => "needs_info", "impact" => "high", "effect" => "crash", "affected_versions" => %w[17 17]))
        .to eq("verdict" => "needs_info", "impact" => nil, "effect" => nil, "affected_versions" => %w[17])
    end

    it "keeps impact and effect for confirmed bugs" do
      expect(described_class.normalize("verdict" => "confirmed_bug", "impact" => "high", "effect" => "crash", "affected_versions" => %w[master 16]))
        .to eq("verdict" => "confirmed_bug", "impact" => "high", "effect" => "crash", "affected_versions" => %w[16 master])
    end

    it "rejects bad values" do
      expect { described_class.normalize("verdict" => "bogus", "affected_versions" => []) }.to raise_error(ArgumentError)
      expect { described_class.normalize("verdict" => "confirmed_bug", "impact" => "huge", "affected_versions" => []) }.to raise_error(ArgumentError)
      expect { described_class.normalize("verdict" => "confirmed_bug", "effect" => "boom", "affected_versions" => []) }.to raise_error(ArgumentError)
      expect { described_class.normalize("verdict" => "needs_info", "affected_versions" => %w[17.x]) }.to raise_error(ArgumentError)
    end

    it "needs impact and effect for a confirmed bug" do
      expect { described_class.normalize("verdict" => "confirmed_bug", "impact" => "", "effect" => "crash", "affected_versions" => []) }
        .to raise_error(ArgumentError, "A confirmed bug needs an impact")
      expect { described_class.normalize("verdict" => "confirmed_bug", "impact" => "low", "affected_versions" => []) }
        .to raise_error(ArgumentError, "A confirmed bug needs an effect")
      expect { described_class.normalize({ "verdict" => "confirmed_bug", "impact" => "low", "affected_versions" => [] }, { "verdict" => "needs_info" }) }
        .to raise_error(ArgumentError, "A confirmed bug needs an effect")
    end

    it "keeps a blank impact or effect a confirmed bug already has" do
      known = { "verdict" => "confirmed_bug", "impact" => "low", "effect" => nil }
      expect(described_class.normalize({ "verdict" => "confirmed_bug", "impact" => "high", "affected_versions" => [] }, known))
        .to include("impact" => "high", "effect" => nil)
    end

    it "takes text only when given" do
      base = { "verdict" => "needs_info", "affected_versions" => [] }
      expect(described_class.normalize(base)).not_to include("summary", "impact_note")
      expect(described_class.normalize(base.merge("summary" => " Words \n", "impact_note" => "  ")))
        .to include("summary" => "Words", "impact_note" => nil)
    end

    it "rejects blank summary and long text" do
      base = { "verdict" => "needs_info", "affected_versions" => [] }
      expect { described_class.normalize(base.merge("summary" => " ")) }.to raise_error(ArgumentError, "Summary can not be blank")
      long = "x" * (Bugs::Values::TEXT_LIMIT + 1)
      expect { described_class.normalize(base.merge("summary" => long)) }.to raise_error(ArgumentError, /longer than 4000/)
      expect { described_class.normalize(base.merge("summary" => "ok", "impact_note" => long)) }.to raise_error(ArgumentError, /longer than 4000/)
    end

    it "keeps unchanged stored text even when blank or long" do
      base = { "verdict" => "needs_info", "affected_versions" => [] }
      long = "x" * (Bugs::Values::TEXT_LIMIT + 1)
      expect(described_class.normalize(base.merge("summary" => long), "summary" => long)["summary"]).to eq(long)
      expect(described_class.normalize(base.merge("summary" => ""), "summary" => nil)["summary"]).to be_nil
      expect(described_class.normalize(base.merge("summary" => " a\r\nb "), "summary" => "a\nb")["summary"]).to eq("a\nb")
      expect { described_class.normalize(base.merge("summary" => ""), "summary" => "a") }.to raise_error(ArgumentError, "Summary can not be blank")
    end

    it "refuses control and format characters in texts, except line breaks and tabs" do
      base = { "verdict" => "needs_info", "affected_versions" => [] }
      expect(described_class.normalize(base.merge("summary" => "a\n\tb"))["summary"]).to eq("a\n\tb")
      [ "a\u0000b", "a\u202Eb", "a\u200Bb", "a\u2028b" ].each do |text|
        expect { described_class.normalize(base.merge("summary" => text)) }.to raise_error(ArgumentError, /Summary has control/)
        expect { described_class.normalize(base.merge("impact_note" => text)) }.to raise_error(ArgumentError, /Impact note has control/)
        expect(described_class.normalize(base.merge("impact_note" => text), { "impact_note" => text })["impact_note"]).to eq(text)
      end
    end

    it "limits the affected versions" do
      base = { "verdict" => "needs_info" }
      many = (1..31).map(&:to_s)
      expect(described_class.normalize(base.merge("affected_versions" => many.first(30)))["affected_versions"].size).to eq(30)
      expect { described_class.normalize(base.merge("affected_versions" => many)) }.to raise_error(ArgumentError, "More than 30 versions")
      expect(described_class.normalize(base.merge("affected_versions" => [ "1234567890" ]))["affected_versions"]).to eq([ "1234567890" ])
      expect { described_class.normalize(base.merge("affected_versions" => [ "12345678901" ])) }
        .to raise_error(ArgumentError, "A version is longer than 10 characters")
    end

    it "does not check versions that stay" do
      kept = (1..31).map(&:to_s) + [ "all supported" ]
      attrs = { "verdict" => "needs_info", "affected_versions" => kept.reverse }
      expect(described_class.normalize(attrs, { "affected_versions" => kept })["affected_versions"]).to eq(kept)
    end

    it "keeps odd versions already known, rejects new ones" do
      known = { "affected_versions" => [ "supported" ] }
      expect(described_class.normalize({ "verdict" => "needs_info", "affected_versions" => [ "17", "supported" ] }, known)["affected_versions"])
        .to eq([ "17", "supported" ])
      expect { described_class.normalize({ "verdict" => "needs_info", "affected_versions" => [ "supported", "junk" ] }, known) }
        .to raise_error(ArgumentError, "bad version junk")
    end
  end
end
