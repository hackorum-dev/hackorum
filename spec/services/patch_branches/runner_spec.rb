require "rails_helper"

RSpec.describe PatchBranches::Runner do
  include_context "git patch sandbox"

  let(:runner) do
    described_class.new(repo_path: fixture.path, worktrees_dir: File.join(@sandbox_dir, "worktrees"), concurrency: 1)
  end

  it "walks the batch and counts one outcome per message" do
    _base, patch = patched(date: Time.current.iso8601)
    applied = message_with_patch(patch)
    broken = message_with_patch("screenshot.png", body: "png")

    counts = runner.run([ applied.id, broken.id ])

    expect(counts).to eq(applied_on_master: 1, extract_failed: 1)
    expect(PatchBranch.find_by(message_id: applied.id))
      .to have_attributes(status: "applied", on_master: true)
    expect(PatchBranch.find_by(message_id: broken.id))
      .to have_attributes(status: "failed", failure_stage: "extract")
  end

  it "counts an unexpected failure and still marks the row" do
    _base, patch = patched
    message = message_with_patch(patch)
    allow_any_instance_of(PatchBranches::Applier).to receive(:apply).and_raise("boom")

    counts = runner.run([ message.id ])

    expect(counts).to eq(error: 1)
    expect(PatchBranch.find_by(message_id: message.id))
      .to have_attributes(status: "failed", failure_stage: "error",
                          failure_reason: a_string_including("boom"))
  end

  it "raises when the repository has no master" do
    FileUtils.mkdir_p(@repo_dir)
    repo.run!("init", "--quiet", "--initial-branch=master")

    expect { runner.run([]) }.to raise_error(/no master ref/)
  end
end
