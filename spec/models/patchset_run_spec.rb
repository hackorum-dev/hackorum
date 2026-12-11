require "rails_helper"

RSpec.describe PatchsetRun do
  describe "#finish!" do
    it "keeps a given duration" do
      run = create(:patchset_run, status: "claimed", started_at: 30.seconds.ago, finished_at: nil, duration_s: nil)
      run.finish!(status: "done", duration_s: 12.5)
      expect(run.reload.duration_s).to eq(12.5)
    end

    it "measures from started_at when none is given" do
      run = create(:patchset_run, status: "running", started_at: 90.seconds.ago, finished_at: nil)
      run.finish!(status: "done", story: "x")
      expect(run.status).to eq("done")
      expect(run.duration_s).to be_within(5).of(90)
    end

    it "falls back to started_at for an explicit nil" do
      run = create(:patchset_run, status: "claimed", started_at: 30.seconds.ago, finished_at: nil, duration_s: nil)
      run.finish!(status: "failed", error: "e", duration_s: nil)
      expect(run.reload.duration_s).to be_within(2).of(30)
    end
  end
end
