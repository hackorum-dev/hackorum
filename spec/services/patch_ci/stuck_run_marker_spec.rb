require "rails_helper"

RSpec.describe PatchCi::StuckRunMarker do
  it "marks long-silent waiting, queued and running branches as infra_error" do
    long_ago = (PatchCi::Config::STUCK_RUN_HOURS + 1).hours.ago
    stuck = create(:patch_branch, ci_status: "pushed_awaiting_ci", pushed_at: long_ago)
    queued = create(:patch_branch, ci_status: "queued", pushed_at: long_ago)
    running = create(:patch_branch, ci_status: "running", pushed_at: long_ago)
    fresh = create(:patch_branch, ci_status: "running", pushed_at: 1.hour.ago)

    described_class.new.call

    expect(stuck.reload.ci_status).to eq("infra_error")
    expect(stuck.ci_skip_reason).to include("no CI verdict")
    expect(queued.reload.ci_status).to eq("infra_error")
    expect(running.reload.ci_status).to eq("infra_error")
    expect(fresh.reload.ci_status).to eq("running")
  end

  it "leaves branches not in a waiting status untouched" do
    done = create(:patch_branch, ci_status: "success",
                  pushed_at: (PatchCi::Config::STUCK_RUN_HOURS + 1).hours.ago)

    described_class.new.call

    expect(done.reload.ci_status).to eq("success")
  end
end
