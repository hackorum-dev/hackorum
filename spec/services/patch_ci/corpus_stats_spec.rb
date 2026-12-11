require "rails_helper"

RSpec.describe PatchCi::CorpusStats do
  let(:master_at) { Time.zone.parse("2026-07-20 12:00:00") }
  let(:repo_state) { create(:patch_ci_repo_state, master_committed_at: master_at, master_commit_height: 100_000) }

  def stats(active_only: false, state: repo_state)
    described_class.new(repo_state: state, active_only: active_only)
  end

  # base_committed_at is set explicitly in every example: the whole section is
  # about where a row lands on a history axis
  def branch(base_age_days: 1, active: true, **attrs)
    topic = create(:topic)
    row = create(:patch_branch, topic: topic,
                                base_committed_at: (base_age_days ? master_at - base_age_days.days : nil),
                                **attrs)
    topic.update_columns(last_message_at: active ? 1.day.ago : (PatchCi::Config::ACTIVE_THREAD_DAYS + 5).days.ago)
    row
  end

  def band_count(rows, band, series: "all")
    rows.find { |row| row[:band] == band && row[:series] == series }&.dig(:count)
  end

  describe "#base_age_distribution" do
    it "bands bases by age, unknown last, in both series with no holes" do
      branch(base_age_days: 0.5)
      branch(base_age_days: nil, active: false)

      rows = stats.base_age_distribution
      expect(rows.select { |row| row[:series] == "all" }.map { |row| row[:band] }).to eq(described_class::BANDS)
      expect(band_count(rows, "<1d")).to eq(1)
      expect(band_count(rows, "unknown")).to eq(1)
      expect(band_count(rows, "<1d", series: "active")).to eq(1)
      expect(band_count(rows, "unknown", series: "active")).to eq(0)
    end
  end

  # the one rule this adds over MasterCheck#counts: the denominator follows the toggle
  it "counts master check tiers under the active-only toggle" do
    branch(last_master_apply_at: nil, active: false)

    expect(stats(active_only: true).master_check_tiers["never"]).to eq(0)
    expect(stats.master_check_tiers["never"]).to eq(1)
  end

  describe "#headline" do
    it "counts patchsets, the shares and the median base age" do
      fresh = branch(base_age_days: 10, ci_status: "success")
      create(:patch_ci_run, patch_branch: fresh, status: "success",
                            image_ref: "ghcr.io/x:t1", image_digest: "sha256:abc")
                            .then { |run| fresh.update!(latest_ci_run: run) }
      branch(base_age_days: 20)

      expect(stats.headline).to include(patchsets: 2, verdict_rate: be_within(0.001).of(0.5),
                                        image_rate: be_within(0.001).of(0.5), recent_rate: 1.0,
                                        median_base_age_days: be_within(0.001).of(15.0))
    end

    it "returns nil shares rather than zero with no patchsets" do
      expect(stats.headline[:verdict_rate]).to be_nil
    end
  end

  it "does not raise from any aggregate, empty or without a repo state" do
    expect { stats.all }.not_to raise_error
    branch(base_age_days: 1)
    expect { stats(state: nil).all }.not_to raise_error
  end

  it "groups outcomes by the base commit's year" do
    branch(base_age_days: 1, ci_status: "success")
    branch(base_age_days: nil, status: "failed", failure_stage: "apply")

    rows = stats.outcome_by_base_year.map { |row| row.slice(:year, :band, :count) }
    expect(rows).to contain_exactly({ year: nil, band: "never_applied", count: 1 }, { year: 2026, band: "success", count: 1 })
  end

  describe "#success_rate_by_base_year" do
    it "is success over rows carrying a verdict" do
      branch(base_age_days: 1, ci_status: "success")
      branch(base_age_days: 1, ci_status: "tests_failed")
      branch(base_age_days: 1, ci_status: nil)

      expect(stats.success_rate_by_base_year.first).to include(verdicts: 2, rate: be_within(0.001).of(0.5))
    end

    it "omits a year with no verdicts rather than dividing by zero" do
      branch(base_age_days: 1, ci_status: nil)

      expect(stats.success_rate_by_base_year).to eq([])
    end
  end

  it "counts each apply failure stage against the year's total" do
    branch(base_age_days: 1, status: "applied")
    branch(base_age_days: 1, status: "failed", failure_stage: "apply")

    row = stats.apply_failures_by_base_year.find { |entry| entry[:year] == 2026 }
    expect(row).to include(total: 2, stages: include("apply" => 1))
  end

  it "medians the successful runs of branches based in that year" do
    row = branch(base_age_days: 1)
    create(:patch_ci_run, patch_branch: row, status: "success", build_seconds: 100, test_seconds: 200, tests_total: 900)
    create(:patch_ci_run, patch_branch: row, status: "success", build_seconds: 200, test_seconds: 400, tests_total: 1000)

    expect(stats.build_cost_by_base_year.sole).to include(year: 2026, build_median: be_within(0.1).of(150),
                                                          test_median: be_within(0.1).of(300),
                                                          tests_median: be_within(0.1).of(950))
  end

  describe "#per_major" do
    it "reports patchsets and run medians per major" do
      row = branch(base_age_days: 1, pg_major: 20, ci_status: "success")
      create(:patch_ci_run, patch_branch: row, pg_major: 20, status: "success",
                            build_seconds: 150, test_seconds: 300, tests_total: 1000,
                            image_digest: "sha256:abc")
                            .then { |run| row.update!(latest_ci_run: run) }

      entry = stats.per_major.find { |candidate| candidate[:pg_major] == 20 }
      expect(entry).to include(patchsets: 1, runs: 1, success_rate: 1.0, build_median: be_within(0.1).of(150),
                               era: "trixie", era_enabled: true)
    end

    it "keeps a major with patchsets but no runs, with nil medians" do
      branch(base_age_days: 1, pg_major: 15)

      entry = stats.per_major.find { |candidate| candidate[:pg_major] == 15 }
      expect(entry).to include(runs: 0, build_median: nil, success_rate: nil)
    end
  end

  it "counts conflict file totals and distinct branches" do
    branch(base_age_days: 1, status: "failed", failure_stage: "apply", conflict_files: %w[a.c a.c])
    branch(base_age_days: 1, status: "failed", failure_stage: "apply", conflict_files: %w[a.c])

    expect(stats.top_conflict_files.sole).to include(name: "a.c", conflicts: 3, branches: 2)
  end

  it "splits active-discussion patchsets by whether they carry a verdict" do
    branch(base_age_days: 1, pg_major: 20, ci_status: "success", active: true)
    branch(base_age_days: 1, pg_major: 20, ci_status: nil, active: true)

    row = stats.coverage_by_era.find { |entry| entry[:era] == "trixie" }
    expect(row).to include(with_verdict: 1, without_verdict: 1)
  end

  it "buckets outcomes by submission file count, unknown without files" do
    row = branch(base_age_days: 1, status: "failed", failure_stage: "apply")
    3.times { |n| create(:patch_submission_file, message: row.message, path: "src/file#{n}.c") }
    branch(base_age_days: 1, ci_status: "success")

    rows = stats.size_vs_outcome.map { |entry| entry.slice(:bucket, :band) }
    expect(rows).to contain_exactly({ bucket: "2-5", band: "never_applied" }, { bucket: "unknown", band: "success" })
  end

  it "counts versions per topic, split by whether the topic was committed" do
    committed = create(:topic)
    first = create(:patch_branch, topic: committed)
    first.update!(superseded_by: create(:patch_branch, topic: committed))
    create(:commit_topic, topic: committed)
    create(:patch_branch, topic: create(:topic))

    rows = stats.patchsets_per_topic.map { |row| row.slice(:series, :versions, :count) }
    expect(rows).to contain_exactly({ series: "committed", versions: 2, count: 1 }, { series: "not committed", versions: 1, count: 1 })
  end
end
