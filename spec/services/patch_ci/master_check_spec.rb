require "rails_helper"

RSpec.describe PatchCi::MasterCheck do
  # master has to be inside the warn window, otherwise every probe old enough
  # to be overdue is still newer than master's commit and reads current instead
  let(:repo_state) { create(:patch_ci_repo_state, master_committed_at: 2.hours.ago) }
  let(:check) { described_class.new(repo_state: repo_state) }

  def branch(last_master_apply_at)
    create(:patch_branch, last_master_apply_at: last_master_apply_at)
  end

  let(:overdue_at) { PatchCi::Config::MASTER_CHECK_WARN_HOURS.hours.ago - 1.minute }

  it_behaves_like "a tier facet" do
    let(:facet) { check }
    let(:rows) { { "current" => -> { branch(1.hour.ago) }, "overdue" => -> { branch(overdue_at) }, "never" => -> { branch(nil) } } }
  end

  it "reads current from master's commit time on, behind and overdue around the warn window" do
    rows = { "current" => repo_state.master_committed_at,
             "behind" => PatchCi::Config::MASTER_CHECK_WARN_HOURS.hours.ago + 1.minute,
             "overdue" => overdue_at }.transform_values { |at| branch(at) }

    tiers = check.with_tier(PatchBranch.all).to_h { |row| [ row.id, row.check_tier ] }
    expect(tiers).to eq(rows.to_h { |tier, row| [ row.id, tier ] })
  end

  # the false-alarm case: an ancient probe against a master that has not moved
  # since is still current, because re-probing could not change the answer
  it "is current for an old probe when master has not moved since" do
    frozen = create(:patch_ci_repo_state, master_committed_at: 10.days.ago)
    row = create(:patch_branch, last_master_apply_at: 9.days.ago)

    tier = described_class.new(repo_state: frozen)
                          .with_tier(PatchBranch.where(id: row.id)).first.check_tier

    expect(tier).to eq("current")
  end

  describe "#due" do
    # one owner: Planner#rebase_scope filters on this too, so the dashboard's
    # "waiting for a rebase" figure cannot drift from what the tier emits
    it "includes a row that has never been probed" do
      row = branch(nil)
      expect(check.due(PatchBranch.all).pluck(:id)).to eq([ row.id ])
    end

    it "includes a row probed before master moved and past the throttle" do
      row = branch((PatchCi::Config::MASTER_CHECK_AFTER_HOURS + 1).hours.ago)
      expect(check.due(PatchBranch.all).pluck(:id)).to eq([ row.id ])
    end

    # probed AFTER master's commit would be excluded by the master-moved half
    # alone, which would not test the throttle at all. This row is on the far
    # side of master and still inside the throttle, so only the throttle can
    # reject it.
    it "excludes a row probed after master moved but inside the throttle window" do
      branch(repo_state.master_committed_at - 1.hour)
      expect(check.due(PatchBranch.all)).to be_empty
    end

    it "excludes a row probed since master last moved" do
      branch(1.minute.ago)
      expect(check.due(PatchBranch.all)).to be_empty
    end

    # the throttle is not the only gate: re-probing against an unchanged master
    # cannot change the answer, however long ago the probe was
    it "excludes an old probe when master has not moved since" do
      frozen = create(:patch_ci_repo_state, master_committed_at: 10.days.ago)
      create(:patch_branch, last_master_apply_at: 9.days.ago)

      expect(described_class.new(repo_state: frozen).due(PatchBranch.all)).to be_empty
    end

    it "matches nothing without a repo state" do
      branch(nil)
      expect(described_class.new(repo_state: nil).due(PatchBranch.all)).to be_empty
    end
  end
end
