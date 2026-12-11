RSpec.shared_context "git patch sandbox" do
  include PatchSeriesHelper

  around do |example|
    Dir.mktmpdir do |dir|
      @sandbox_dir = dir
      @repo_dir = File.join(dir, "repo")
      @patch_dir = File.join(dir, "patches")
      FileUtils.mkdir_p(@patch_dir)
      example.run
    end
  end

  let(:fixture) { GitFixtureRepo.new(@repo_dir) }
  let(:repo) { PatchBranches::GitRepo.new(fixture.path) }

  # lazy: git worktree add needs a commit on master
  def worktree
    @worktree ||= begin
      path = File.join(@sandbox_dir, "wt")
      repo.run!("worktree", "add", "--detach", path, "master")
      PatchBranches::GitRepo.new(path)
    end
  end

  # base commit with files, plus a patch on top of it -> [ base_sha, patch_path ]
  def patched(files: { "a.c" => "v1\n" }, change: { "a.c" => "v2\n" }, **commit)
    base = fixture.commit(subject: "base", files: files, **commit)
    path, content = change.first
    [ base, generate_patch(fixture.path, base, path, content, @patch_dir) ]
  end

  def message_with_patch(patch, name: File.basename(patch), body: File.binread(patch))
    message = create(:message)
    create(:attachment, message: message, file_name: name, body: Base64.encode64(body))
    message.reload
  end

  # git says "Applied patch cleanly" to this and changes nothing
  def context_patch(path = "a.c", name: "context.patch")
    File.join(@patch_dir, name).tap do |file|
      File.write(file, <<~PATCH)
        diff --git a/#{path} b/#{path}
        new file mode 100644
        index 4c83a63..b5f4ccf
        *** a/#{path}
        --- b/#{path}
        *************** context
        *** 1,3 ****
          line1
        ! line2
          line3
        --- 1,3 ----
          line1
        ! CHANGED
          line3
      PATCH
    end
  end
end
