require "rails_helper"

RSpec.describe PatchCi::RepoRecovery do
  around do |example|
    Dir.mktmpdir do |dir|
      @repo_dir = File.join(dir, "repo")
      @wt_dir = File.join(dir, "wt")
      example.run
    end
  end

  let(:fixture) { GitFixtureRepo.new(@repo_dir) }
  let(:repo) { PatchBranches::GitRepo.new(fixture.path) }

  before do
    fixture.commit(subject: "base", files: { "a.c" => "v1\n" })
    repo.ensure_worktree!(@wt_dir)
  end

  it "removes stale locks and temporary pack files in main repo and worktree" do
    main_git = File.join(@repo_dir, ".git")
    wt_git = described_class.git_dir_for(@wt_dir)

    stale = [
      File.join(main_git, "packed-refs.lock"),
      File.join(main_git, "refs", "heads", "master.lock"),
      File.join(main_git, "objects", "pack", "tmp_pack_abc123"),
      File.join(main_git, "objects", "pack", "tmp_idx_abc123"),
      File.join(wt_git, "index.lock"),
      File.join(wt_git, "HEAD.lock")
    ]
    keep = File.join(main_git, "objects", "pack", "pack-real.pack")
    (stale + [ keep ]).each do |path|
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "x")
    end

    removed = described_class.clean!(repo_dir: @repo_dir, worktree_dir: @wt_dir)

    expect(removed).to match_array(stale)
    stale.each { |path| expect(File.exist?(path)).to be(false) }
    expect(File.exist?(keep)).to be(true)
  end
end
