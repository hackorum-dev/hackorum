require "rails_helper"

RSpec.describe PatchCi::RunStats do
  # a fixed instant, not Time.current arithmetic: bucket boundaries are the whole
  # point here and a spec that computes them the same way the code does proves
  # nothing
  let(:now) { Time.zone.parse("2026-07-20 12:00:00") }

  def run(completed_at: now - 1.hour, status: "success", **attrs)
    branch = attrs.delete(:patch_branch) || create(:patch_branch)
    create(:patch_ci_run, patch_branch: branch, status: status,
                          completed_at: completed_at, **attrs)
  end

  def stats(since: now - 7.days, gran: "day")
    described_class.new(since: since, gran: gran, now: now)
  end

  def volume_for(rows, band)
    rows.select { |row| row[:band] == band }.sum { |row| row[:count] }
  end

  describe "#volume_by_status" do
    it "counts terminal runs one bucket per band" do
      run(status: "success")
      run(status: "success")
      run(status: "tests_failed")
      run(status: "running", completed_at: now - 1.hour)

      rows = stats.volume_by_status
      expect(volume_for(rows, "success")).to eq(2)
      expect(volume_for(rows, "tests_failed")).to eq(1)
      expect(rows.sum { |row| row[:count] }).to eq(3)
    end

    # ci_stacked_bar_spec does colors.fetch(band) - a band BAND_SQL can produce
    # that STATUS_BANDS does not know is a KeyError, a 500 on /ci/stats
    it "maps every terminal status to a known band" do
      PatchCiRun::TERMINAL_STATUSES.each { |status| run(status: status) }

      expect(stats.volume_by_status.map { |row| row[:band] }.uniq - CiStatsHelper::STATUS_BANDS).to eq([])
    end
  end

  describe "#success_rate" do
    it "is success over terminal per bucket" do
      3.times { run(status: "success") }
      run(status: "tests_failed")

      expect(stats.success_rate.first).to include(total: 4, rate: be_within(0.001).of(0.75))
    end

    it "returns no rows rather than a nil rate when the window is empty" do
      expect(stats.success_rate).to eq([])
    end
  end

  it "medians durations by era family, a major no family serves and a null one as unknown" do
    run(pg_major: 14, build_seconds: 100, test_seconds: 200)
    run(pg_major: 15, build_seconds: 200, test_seconds: 400)
    run(pg_major: 7, build_seconds: 100)
    run(pg_major: nil, build_seconds: 200)

    rows = stats.durations_by_era.index_by { |row| row[:era] }
    expect(rows.keys).to contain_exactly("bullseye", "unknown")
    # median of 100 and 200 across the family, not a median of two medians
    expect(rows["bullseye"]).to include(build_median: be_within(0.1).of(150), test_median: be_within(0.1).of(300))
    expect(rows["unknown"][:build_median]).to be_within(0.1).of(150)
  end

  describe "ccache" do
    def ccache_run(hit:, miss:, **attrs)
      run(payload: { "ccache" => { "hit" => hit, "miss" => miss } }, **attrs)
    end

    it "reads the payload once for both charts, including runs without build times in the median" do
      ccache_run(hit: "1", miss: 3, build_seconds: nil)
      ccache_run(hit: 3, miss: 1, build_seconds: 90)

      queries = captured_queries do
        charts = stats.all
        expect(charts[:ccache_hit_rate].sole).to include(runs: 2, rate: 0.5)
        expect(charts[:build_vs_ccache]).to eq([ { build_seconds: 90, rate: 0.75 } ])
      end
      expect(queries.grep(/ccache/i).sole.scan(/\bpayload\b/i).size).to eq(1)
    end

    it "keeps both charts and health counts through a partial backfill" do
      old = ccache_run(hit: "8", miss: 2, build_seconds: 90, image_digest: nil)
      old.update_columns(payload: old.payload.merge("build" => { "ok" => true }, "ingest_error" => ""),
                         ccache_hit: nil, ccache_miss: nil, build_ok: nil, has_ingest_error: nil)
      bad = run(payload: { ccache: { hit: "x", miss: 1 } })
      bad.update_columns(has_ingest_error: nil, build_ok: nil, ccache_miss: nil)
      ccache_run(hit: 2, miss: 8, build_seconds: nil)

      check = lambda do
        result = stats.all
        expect(result[:ccache_hit_rate].sole).to include(runs: 2, rate: 0.5)
        expect(result[:build_vs_ccache]).to eq([ { build_seconds: 90, rate: 0.8 } ])
        expect(result[:infra_health]).to include(ingest_error: 1, no_image: 1)
      end
      check.call
      expect { expect(PatchCiRun.backfill_payload_stats).to eq(2) }.not_to change { old.reload.updated_at }
      expect(old).to have_attributes(ccache_hit: 8, ccache_miss: 2, build_ok: true, has_ingest_error: true)
      expect(PatchCiRun.backfill_payload_stats).to eq(0)
      check.call
    end

    it "computes the median hit rate per bucket and pairs it with build seconds" do
      ccache_run(hit: 1, miss: 9, build_seconds: 120)
      ccache_run(hit: 3, miss: 7, build_seconds: 120)

      expect(stats.ccache_hit_rate.first[:rate]).to be_within(0.001).of(0.2)
      expect(stats.build_vs_ccache.map { |point| point[:rate] }).to contain_exactly(
        be_within(0.001).of(0.1), be_within(0.001).of(0.3))
    end

    # payload json comes off the CI box: a value that is not a small
    # non-negative integer, or would overflow ::bigint, or divides by zero
    # must drop the run, not 500 the page
    it "skips runs whose ccache values are not usable counts" do
      ccache_run(hit: 1, miss: 1)
      ccache_run(hit: "lots", miss: 5)
      ccache_run(hit: { "nested" => 1 }, miss: 5)
      ccache_run(hit: -3, miss: 5)
      ccache_run(hit: ("9" * 28).to_i, miss: 5)
      ccache_run(hit: 0, miss: 0)
      run(payload: { "ccache" => [ "hit", "miss" ] })
      run(payload: { "ccache" => "unknown" })
      run(payload: { "ingest_error" => "boom" })

      expect(stats.ccache_hit_rate.sole[:runs]).to eq(1)
    end
  end

  it "reports the median waits from push to queued and from queued to started" do
    branch = create(:patch_branch, pushed_at: now - 4.hours)
    run(patch_branch: branch, queued_at: now - 4.hours + 30.seconds, started_at: now - 4.hours + 90.seconds)

    expect(stats.queue_latency.first).to include(queue_median: be_within(0.1).of(30), start_median: be_within(0.1).of(60))
  end

  describe "#average_concurrency" do
    it "gives a straddling run a fractional share of each bucket, not a full count in both" do
      # covers the second half of the 00:00 hour and the first quarter of the 01:00 hour
      run(queued_at: Time.zone.parse("2026-07-20 00:30:00"),
          completed_at: Time.zone.parse("2026-07-20 01:15:00"))

      rows = stats(gran: "hour").average_concurrency
      by_bucket = rows.index_by { |row| row[:bucket] }
      expect(by_bucket[Time.zone.parse("2026-07-20 00:00:00")][:concurrency]).to be_within(0.001).of(0.5)
      expect(by_bucket[Time.zone.parse("2026-07-20 01:00:00")][:concurrency]).to be_within(0.001).of(0.25)
    end

    it "includes the full first bucket and stops open runs at now" do
      run(queued_at: now - 4.hours, completed_at: now - 90.minutes)
      run(queued_at: now - 80.minutes, completed_at: nil, status: "running")
      run(queued_at: now + 2.hours, completed_at: now + 3.hours)
      rows = stats(gran: "hour", since: now - 70.minutes).average_concurrency
      expect(rows.map { |r| r[:concurrency] }).to eq([ 50.0 / 60, 1.0, 0.0 ])
    end

    it "reports zero, not nil, for an empty bucket and skips a run with no queued_at" do
      run(queued_at: now - 3.hours, completed_at: now - 3.hours + 5.minutes)
      run(queued_at: nil)

      concurrency = stats(gran: "hour", since: now - 3.hours).average_concurrency.map { |row| row[:concurrency] }
      expect(concurrency).to include(0.0)
      expect(concurrency).not_to include(nil)
    end
  end

  it "bands runs by the lag from posting to queueing" do
    lag = lambda do |seconds, **attrs|
      topic = create(:topic)
      message = create(:message, topic: topic, created_at: now - 5.days)
      run(patch_branch: create(:patch_branch, topic: topic, message: message), queued_at: message.created_at + seconds, **attrs)
    end
    lag.call(24.hours - 60.seconds)
    lag.call(24.hours)
    lag.call(8.days)
    lag.call(730.days)
    lag.call(1.hour, queued_at: nil)

    expect(stats.push_lag.to_h { |row| [ row[:band], row[:count] ] })
      .to eq("same day" => 1, "days" => 1, "weeks" => 1, "older" => 1, "unknown" => 1)
  end

  it "classifies pushes as first, rebase on a new head_sha and retry on the same one" do
    branch = create(:patch_branch)
    %w[aaa bbb bbb].each_with_index do |sha, index|
      create(:patch_ci_run, patch_branch: branch, head_sha: sha, status: "success", completed_at: now - (3 - index).hours)
    end

    expect(stats.push_kind.to_h { |row| [ row[:kind], row[:count] ] }).to eq("first_push" => 1, "rebase" => 1, "retry" => 1)
  end

  it "buckets by how many suites a run failed" do
    run(status: "tests_failed", failed_tests: %w[a])
    run(status: "tests_failed", failed_tests: %w[a b c])

    expect(stats.failure_concentration).to include({ failures: 1, runs: 1 }, { failures: 3, runs: 1 })
  end

  it "counts failing tests in total and by distinct branch" do
    first = create(:patch_branch)
    run(patch_branch: first, status: "tests_failed", failed_tests: %w[regress/psql regress/psql])
    run(patch_branch: create(:patch_branch), status: "tests_failed", failed_tests: %w[regress/psql])

    expect(stats.top_failing_tests.first).to include(name: "regress/psql", failures: 3, branches: 2)
  end

  describe "#headline" do
    it "reports counts and medians" do
      run(status: "success", build_seconds: 100, test_seconds: 200,
          queued_at: now - 2.hours, started_at: now - 2.hours + 30.seconds)
      run(status: "tests_failed", build_seconds: 300, test_seconds: 400)

      expect(stats.headline).to include(runs: 2, success_rate: be_within(0.001).of(0.5),
                                        build_median: be_within(0.1).of(200), test_median: be_within(0.1).of(300))
    end

    it "returns nil rates rather than zero when there are no runs" do
      expect(stats.headline).to include(runs: 0, success_rate: nil, infra_rate: nil)
    end
  end

  it "counts infra errors, ingest errors and missing payloads" do
    run(status: "infra_error", payload: { "status" => "infra_error" })
    run(payload: { "ingest_error" => "unparsable" })
    run(payload: nil)

    expect(stats.infra_health).to include(infra_error: 1, ingest_error: 1, no_payload: 1)
  end

  it "counts same-sha reruns and the ones that changed verdict" do
    changed = create(:patch_branch)
    create(:patch_ci_run, patch_branch: changed, head_sha: "aaa", status: "tests_failed", completed_at: now - 2.hours)
    create(:patch_ci_run, patch_branch: changed, head_sha: "aaa", status: "success", completed_at: now - 1.hour)
    agreed = create(:patch_branch)
    2.times do |i|
      create(:patch_ci_run, patch_branch: agreed, head_sha: "aaa", status: "success", completed_at: now - (2 - i).hours)
    end

    expect(stats.rerun_agreement).to eq(pairs: 2, changed: 1)
  end

  it "does not raise from any aggregate over an empty window" do
    expect { stats(gran: "week").all }.not_to raise_error
  end
end
