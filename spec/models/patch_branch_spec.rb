require "rails_helper"

RSpec.describe PatchBranch do
  # the two dashboard sections split the branch statuses between them; anything
  # outside both never reaches either list, so make that set an explicit choice
  it "leaves only ci_none and push_failed out of both dashboard scopes" do
    covered = PatchCiRun::IN_FLIGHT_BRANCH_STATUSES + PatchCiRun::TERMINAL_STATUSES
    expect(PatchCiRun::STATUSES - covered).to eq(%w[ci_none push_failed])
  end

  # nil means "no run"; a row that never went through BranchRows must not be
  # able to render as one
  it "raises when the run summary was never attached" do
    row = build(:patch_branch)

    expect { row.latest_run_summary }.to raise_error(/not attached/)

    row.latest_run_summary = nil

    expect(row.latest_run_summary).to be_nil
  end

  describe "behind math" do
    it "behind_commits/behind_days against a repo state" do
      travel_to Time.current do
        state = PatchCiRepoState.refresh!(master_sha: "a" * 40,
                                          master_committed_at: Time.current,
                                          master_commit_height: 1000)
        row = create(:patch_branch, base_commit_height: 900,
                     base_committed_at: 10.days.ago)
        expect(row.behind_commits(state)).to eq(100)
        expect(row.behind_days(state)).to eq(10)
        expect(row.behind_commits(nil)).to be_nil
        expect(create(:patch_branch).behind_commits(state)).to be_nil
      end
    end
  end
end
