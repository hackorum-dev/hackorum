require "rails_helper"

RSpec.describe PatchCiRun do
  it "refuses a duplicate run id and attempt" do
    existing = create(:patch_ci_run)
    dup = build(:patch_ci_run, github_run_id: existing.github_run_id,
                               run_attempt: existing.run_attempt)
    expect { dup.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
  end

  it "allows a second attempt of the same run" do
    existing = create(:patch_ci_run)
    second = build(:patch_ci_run, patch_branch: existing.patch_branch,
                                  github_run_id: existing.github_run_id,
                                  run_attempt: 2)
    expect(second.save).to be(true)
  end

  it "refreshes stats on payload replacement and removal" do
    run = create(:patch_ci_run, payload: { ccache: { hit: "999999999999999", miss: "0002" },
                                           build: { ok: "true" }, ingest_error: false })
    expect(run.reload).to have_attributes(ccache_hit: 999_999_999_999_999, ccache_miss: 2,
                                          build_ok: true, has_ingest_error: true)

    run.update!(payload: { ccache: { hit: "9999999999999999", miss: 0 }, ingest_error: nil })
    expect(run.reload).to have_attributes(ccache_hit: nil, ccache_miss: 0, build_ok: false, has_ingest_error: false)
    run.update!(payload: nil)
    expect(run.reload).to have_attributes(ccache_hit: nil, ccache_miss: nil, build_ok: false, has_ingest_error: false)
  end

  describe ".settled_keys" do
    let(:branch) { create(:patch_branch, pushed_head_sha: "a" * 40) }

    def stored(id, sha: "a" * 40, **attrs)
      create(:patch_ci_run, patch_branch: branch, github_run_id: id, head_sha: sha, payload: { "schema" => 1 }, **attrs)
    end

    it "settles promoted runs, runs a re-run replaced and runs the branch moved past" do
      branch.update!(latest_ci_run_id: stored(7).id)
      stored(8)
      other = create(:patch_branch, pushed_head_sha: "b" * 40)
      create(:patch_ci_run, patch_branch: other, github_run_id: 9, head_sha: "a" * 40, payload: { "schema" => 1 })

      expect(described_class.settled_keys([ 7, 8, 9, 10 ])).to contain_exactly([ 7, 1 ], [ 8, 1 ], [ 9, 1 ])
    end

    it "keeps re-reading an unpromoted verdict of the pushed sha, an ingest error and a running run" do
      stored(7)
      stored(8, sha: "c" * 40, status: "infra_error", payload: { "ingest_error" => "boom" })
      stored(9, status: "running")

      expect(described_class.settled_keys([ 7, 8, 9 ])).to be_empty
    end
  end

  it "cascades at the database level when callbacks are bypassed" do
    run = create(:patch_ci_run)
    branch = run.patch_branch
    branch.update!(latest_ci_run_id: run.id)
    branch.topic.update_columns(last_message_id: nil)

    # a re-import deletes in bulk, so no Rails callback ever fires
    Message.where(id: branch.message_id).delete_all

    expect(PatchBranch.where(id: branch.id)).to be_empty
    expect(PatchCiRun.where(id: run.id)).to be_empty
  end

  it "nullifies latest_ci_run_id on the branch when just that run is deleted" do
    run = create(:patch_ci_run)
    branch = run.patch_branch
    branch.update!(latest_ci_run_id: run.id)

    run.destroy!

    expect(branch.reload.latest_ci_run_id).to be_nil
  end
end
