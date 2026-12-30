require "rails_helper"

RSpec.describe PatchBranches::Applier do
  include_context "git patch sandbox"

  it "treats a series list with a later From: line as a bare attachment" do
    base, good_patch = patched
    series = File.join(@patch_dir, "series.patch")
    File.write(series, "# This series applies on GIT commit x\n../secret.txt\nFrom: x.patch\n")
    File.write(File.join(@sandbox_dir, "secret.txt"), "outside marker\n")
    File.write(File.join(@patch_dir, "From: x.patch"), "placeholder\n")

    wt = worktree
    output = []
    allow(wt).to receive(:run).and_wrap_original do |run, *args, **opts|
      run.call(*args, **opts).tap { |r| output << r.output }
    end
    result = described_class.new(wt).apply(base, [ series, good_patch ], "t1_1")

    expect(output.join).not_to include("outside marker")
    expect(wt).to have_received(:run).with("apply", "--3way", "--", series)
    expect(result).to be_success
    expect(repo.run!("show", "t1_1:a.c").stdout).to eq("v2\n")
  end

  it "forces mbox for mail with headers before From:" do
    base, patch = patched
    File.write(patch, "X-Mailer: test\n" + File.read(patch).lines.drop(1).join)
    wt = worktree
    allow(wt).to receive(:run).and_call_original

    expect(described_class.new(wt).apply(base, [ patch ], "t2_1")).to be_success
    expect(wt).to have_received(:run).with(*described_class::IDENTITY, "am", "--patch-format=mbox", any_args)
  end

  context "with a base64 mail before another patch" do
    def apply_encoded_series(prefix)
      base, first = patched(files: { "a.c" => "v1\n", "b.c" => "v1\n" })
      headers, body = File.binread(first).split("\n\n", 2)
      File.binwrite(first, "#{prefix}#{headers}\nMIME-Version: 1.0\nContent-Transfer-Encoding: base64\n\n" +
                           Base64.encode64(body))
      second = generate_patch(fixture.path, base, "b.c", "v2\n", @patch_dir, subject: "second")
      described_class.new(worktree).apply(base, [ first, second ], "both")
    end

    [ "\n", " \t\r\n", ">", " " ].each do |prefix|
      it "applies both changes with #{prefix.inspect} before the envelope" do
        expect(apply_encoded_series(prefix)).to be_success
        expect(repo.run!("show", "both:a.c").stdout).to eq("v2\n")
        expect(repo.run!("show", "both:b.c").stdout).to eq("v2\n")
        expect(repo.run!("log", "-1", "--format=%an|%s", "both^").stdout).to eq("t|change\n")
      end
    end

    [ "intro\n", "\xEF\xBB\xBF".b, "--- Forwarded ---\n" ].each do |prefix|
      it "rejects the series with #{prefix.inspect} before the envelope" do
        expect(apply_encoded_series(prefix)).not_to be_success
        expect(repo.rev_parse("both")).to be_nil
      end
    end
  end

  context "with quoted-printable mail" do
    def apply_quoted(prefix, encoding: "quoted-printable")
      base, patch = patched(change: { "a.c" => "a=b\n" })
      headers, body = File.binread(patch).split("\n\n", 2)
      File.binwrite(patch, "#{prefix}#{headers}\nMIME-Version: 1.0\nContent-Transfer-Encoding: #{encoding}\n\n" +
                           [ body ].pack("M"))
      described_class.new(worktree).apply(base, [ patch ], "quoted")
    end

    [ " ", "\t", "\n " ].each do |prefix|
      it "decodes the source with #{prefix.inspect} before the envelope" do
        expect(apply_quoted(prefix)).to be_success
        expect(repo.run!("show", "quoted:a.c").stdout).to eq("a=b\n")
      end
    end

    [ "intro\n", "\xEF\xBB\xBF".b, "--- Forwarded ---\n" ].each do |prefix|
      it "rejects encoded hunks with #{prefix.inspect} before the envelope" do
        expect(apply_quoted(prefix)).not_to be_success
        expect(repo.rev_parse("quoted")).to be_nil
      end
    end

    it "recognizes a folded transfer encoding before a bare apply" do
      expect(apply_quoted("intro\n", encoding: "\r\n Quoted-Printable")).not_to be_success
    end
  end

  it "allows a bare diff to add a transfer encoding header" do
    base = fixture.commit(subject: "base", files: { "a.c" => "v1\n" })
    content = "Content-Transfer-Encoding: base64\n"
    after = fixture.commit(subject: "after", files: { "a.c" => content })
    patch = generate_diff(fixture.path, base, after, @patch_dir)

    expect(described_class.new(worktree).apply(base, [ patch ], "bare")).to be_success
    expect(repo.run!("show", "bare:a.c").stdout).to eq(content)
  end

  [ "\n", "\r\n" ].each do |newline|
    it "allows a plain diff with #{newline.inspect} headers and an encoding line" do
      base = fixture.commit(subject: "base", files: { "a.c" => "v1\n" })
      patch = File.join(@patch_dir, "plain.diff")
      File.binwrite(patch, "--- a/a.c#{newline}+++ b/a.c#{newline}" +
                          "@@ -1 +1 @@\n-v1\n+Content-Transfer-Encoding: base64\n")

      expect(described_class.new(worktree).apply(base, [ patch ], "plain")).to be_success
      expect(repo.run!("show", "plain:a.c").stdout).to eq("Content-Transfer-Encoding: base64\n")
    end
  end

  it "does not write through a symlink added by an earlier patch" do
    base = fixture.commit(subject: "base")
    File.symlink(@patch_dir, File.join(fixture.path, "link"))
    repo.run!("add", "link")
    repo.run!("commit", "-qm", "add link")
    link = repo.run!("format-patch", "-1", "-o", @patch_dir).stdout.strip
    repo.run!("reset", "--hard", base)
    after = fixture.commit(subject: "add file", files: { "link/new" => "content\n" })
    diff = generate_diff(fixture.path, base, after, @patch_dir)

    result = described_class.new(worktree).apply(base, [ link, diff ], "t5_1")

    expect(result.failed_patch).to eq(File.basename(diff))
    expect(File.exist?(File.join(@patch_dir, "new"))).to be(false)
  end

  # what a SIGKILL during git am leaves behind: enough of the state for git to
  # call it a rebase in progress, with an abort-safety it cannot parse
  def wedge_am_state(wt)
    dir = File.expand_path(wt.run!("rev-parse", "--git-path", "rebase-apply").stdout.strip, wt.dir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "next"), "1\n")
    File.write(File.join(dir, "last"), "1\n")
    File.write(File.join(dir, "applying"), "")
    File.write(File.join(dir, "abort-safety"), "truncated")
    dir
  end

  it "reports conflicts with the offending files" do
    _old, patch = patched(change: { "a.c" => "patched\n" })
    head = fixture.commit(subject: "head", files: { "a.c" => "conflicting\n" })

    wt = worktree
    result = described_class.new(wt).apply(head, [ patch ], "t3_1")

    expect(result).not_to be_success
    expect(result).not_to be_infra
    expect(result.conflict_files).to include("a.c")
    expect(result.failed_patch).to eq(File.basename(patch))
    expect(repo.rev_parse("t3_1")).to be_nil
    expect(wt.run!("status", "--porcelain").stdout).to eq("")
  end

  it "reports conflicts for a bare diff with a 3-way merge" do
    old = fixture.commit(subject: "old", files: { "a.c" => "v1\n" })
    after = fixture.commit(subject: "after", files: { "a.c" => "patched\n" })
    head = fixture.commit(subject: "head", files: { "a.c" => "conflicting\n" })
    diff = generate_diff(fixture.path, old, after, @patch_dir)

    result = described_class.new(worktree).apply(head, [ diff ], "t4_1")

    expect(result).not_to be_success
    expect(result.conflict_files).to include("a.c")
  end

  it "drops a cover letter with no diff content in a series" do
    base, good_patch = patched

    cover = File.join(@patch_dir, "0000-cover-letter.patch")
    File.write(cover, <<~MBOX)
      From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001
      From: t <t@example.com>
      Date: Sat, 25 Jul 2026 00:00:00 +0000
      Subject: [PATCH 0/1] *** SUBJECT HERE ***

      *** BLURB HERE ***

      t (1):
        change

    MBOX

    result = described_class.new(worktree).apply(base, [ cover, good_patch ], "t6_1")

    expect(result).to be_success
    branch_sha = repo.rev_parse("t6_1")
    expect(repo.run!("show", "#{branch_sha}:a.c").stdout).to eq("v2\n")
  end

  it "skips a degenerate bare diff and applies the good one in a series" do
    base = fixture.commit(subject: "base", files: { "a.c" => "v1\n" })
    after = fixture.commit(subject: "after", files: { "a.c" => "v2\n" })
    diff = generate_diff(fixture.path, base, after, @patch_dir)

    junk = File.join(@patch_dir, "0000-junk.diff")
    File.write(junk, "this is not a diff\n")

    result = described_class.new(worktree).apply(base, [ junk, diff ], "t7_1")

    expect(result).to be_success
    branch_sha = repo.rev_parse("t7_1")
    expect(repo.run!("show", "#{branch_sha}:a.c").stdout).to eq("v2\n")
  end

  it "retries with --directory when the patch was generated from a subdirectory" do
    base = fixture.commit(subject: "base",
                          files: { "src/backend/foo.c" => "line1\nline2\nline3\nline4\n" })

    sub = GitFixtureRepo.new(File.join(@sandbox_dir, "subrepo"))
    sub_base = sub.commit(subject: "base", files: { "backend/foo.c" => "line1\nline2\nline3\n" })
    patch = generate_patch(sub.path, sub_base, "backend/foo.c",
                           "line1\nCHANGED\nline3\n", @patch_dir)

    result = described_class.new(worktree).apply(base, [ patch ], "t9_1")

    expect(result).to be_success
    expect(result.output).to include("--directory=src/")
    branch_sha = repo.rev_parse("t9_1")
    expect(repo.run!("show", "#{branch_sha}:src/backend/foo.c").stdout)
      .to eq("line1\nCHANGED\nline3\nline4\n")
  end

  it "keeps the original failure when no prefix qualifies" do
    base = fixture.commit(subject: "base", files: { "src/backend/foo.c" => "v1\n" })

    sub = GitFixtureRepo.new(File.join(@sandbox_dir, "subrepo"))
    sub_old = sub.commit(subject: "old", files: { "elsewhere/foo.c" => "e1\ne2\ne3\n" })
    sub_new = sub.commit(subject: "new", files: { "elsewhere/foo.c" => "e1\nX\ne3\n" })
    diff = generate_diff(sub.path, sub_old, sub_new, @patch_dir)

    wt = worktree
    result = described_class.new(wt).apply(base, [ diff ], "t10_1")

    expect(result).not_to be_success
    expect(result.output).to include("elsewhere/foo.c: does not exist in index")
    expect(repo.rev_parse("t10_1")).to be_nil
    expect(wt.run!("status", "--porcelain").stdout).to eq("")
  end

  it "fails a series that produces no commits instead of recording a phantom branch" do
    base = fixture.commit(subject: "base", files: { "a.c" => "v1\n" })

    junk = File.join(@patch_dir, "0000-junk.diff")
    File.write(junk, "this is not a diff\n")

    result = described_class.new(worktree).apply(base, [ junk ], "t8_1")

    expect(result).not_to be_success
    expect(result.output).to match(/no commits/)
    expect(repo.rev_parse("t8_1")).to be_nil
  end

  it "treats a context diff as a failure, not an empty skip" do
    base = fixture.commit(subject: "base", files: { "a.c" => "line one\nline two\n" })

    ctx = File.join(@patch_dir, "fix.diff")
    File.write(ctx, <<~PATCH)
      *** a/a.c
      --- b/a.c
      ***************
      *** 1,2 ****
      ! line one
        line two
      --- 1,2 ----
      ! line 1
        line two
    PATCH

    result = described_class.new(worktree).apply(base, [ ctx ], "t9_1")

    expect(result).not_to be_success
    expect(result.output).to match(/unsupported patch format/)
    expect(repo.rev_parse("t9_1")).to be_nil
  end

  it "backdates commits to committed_at and reproduces the same sha" do
    base, patch = patched
    after = fixture.commit(subject: "after", files: { "a.c" => "v3\n" })
    diff = generate_diff(fixture.path, base, after, @patch_dir)
    submitted = Time.utc(2021, 3, 4, 5, 6, 7)

    wt = worktree
    applier = described_class.new(wt)

    expect(applier.apply(base, [ patch ], "t11_1", committed_at: submitted)).to be_success
    committer = repo.run!("log", "-1", "--format=%cI", "t11_1").stdout.strip
    expect(Time.parse(committer)).to eq(submitted)

    first_sha = repo.rev_parse("t11_1")
    expect(applier.apply(base, [ patch ], "t11_1", committed_at: submitted)).to be_success
    expect(repo.rev_parse("t11_1")).to eq(first_sha)

    expect(applier.apply(base, [ diff ], "t11_2", committed_at: submitted)).to be_success
    author, committer = repo.run!("log", "-1", "--format=%aI %cI", "t11_2").stdout.strip.split
    expect(Time.parse(author)).to eq(submitted)
    expect(Time.parse(committer)).to eq(submitted)
  end

  # A killed apply leaves the am state directory behind, and git refuses every
  # later mbox apply while it is there ("previous rebase directory ... still
  # exists"). `am --abort` is not enough to get out of it: with an unreadable
  # abort-safety it dies before removing anything, and older git also gives up
  # once HEAD has moved. So the state has to go whether git agrees or not.
  it "applies over a leftover am state directory that the abort cannot clear" do
    base, patch = patched
    wt = worktree
    wedge_am_state(wt)

    result = described_class.new(wt).apply(base, [ patch ], "t11_1")

    expect(result).to be_success
    expect(repo.rev_parse("t11_1")).not_to be_nil
  end

  # the wedge signature above, seen from the caller: git refused before it ever
  # looked at the patch, so this failure says nothing about whether the patch
  # applies and must not be stored as if it did
  it "marks a git-level refusal as infra rather than a patch failure" do
    base, patch = patched
    wt = worktree
    allow(wt).to receive(:run).and_call_original
    allow(wt).to receive(:run).with(*described_class::IDENTITY, "am", any_args)
      .and_return(PatchBranches::GitRepo::Result.new(
        "", "fatal: previous rebase directory /x/rebase-apply still exists but mbox given.", 128))

    result = described_class.new(wt).apply(base, [ patch ], "t12_1")

    expect(result).not_to be_success
    expect(result).to be_infra
  end

  # git reports "Applied patch cleanly" for a format it cannot read (a context
  # diff with a git header, here) and changes nothing. The branch that comes out
  # holds an empty commit, which CI then happily reports as a pass, so the empty
  # result has to be the failure it is.
  it "fails a patch git applies cleanly without changing anything" do
    base = fixture.commit(subject: "base", files: { "a.c" => "line1\nline2\nline3\n" })
    result = described_class.new(worktree).apply(base, [ context_patch ], "t14_1")

    expect(result).not_to be_success
    expect(result).to be_empty_result
    expect(result.output).to include("unsupported patch format")
    expect(repo.rev_parse("t14_1")).to be_nil
  end

  # The same unreadable format, with the declared files missing from the base:
  # git materialises them from the headers, empty, so the tree does change and
  # "changed nothing" does not catch it. The format is the thing to reject - git
  # cannot apply a context diff at all, whatever the base looks like.
  it "fails a context diff instead of creating the files it declares empty" do
    base = fixture.commit(subject: "base", files: { "a.c" => "v1\n" })
    result = described_class.new(worktree).apply(base, [ context_patch("gone.c", name: "context-new.patch") ], "t16_1")

    expect(result).not_to be_success
    expect(result).to be_empty_result
    expect(result.output).to include("unsupported patch format")
    expect(repo.rev_parse("t16_1")).to be_nil
  end

  # the other way to change nothing: the patch is already in the base, which is
  # what an old patchset looks like once it has been committed upstream
  it "fails a patch whose changes are already in the base" do
    _old = fixture.commit(subject: "old", files: { "a.c" => "v1\n" })
    after = fixture.commit(subject: "after", files: { "a.c" => "v2\n" })
    diff = generate_diff(fixture.path, repo.rev_parse("#{after}~1"), after, @patch_dir)

    result = described_class.new(worktree).apply(after, [ diff ], "t15_1")

    expect(result).not_to be_success
    expect(result).to be_empty_result
    expect(result.output).to include("already in the base")
    expect(repo.rev_parse("t15_1")).to be_nil
  end

  it "removes the stale branch when a re-apply fails, and the worktree stays usable" do
    old, good = patched
    head = fixture.commit(subject: "head", files: { "a.c" => "conflicting\n" })

    wt = worktree
    applier = described_class.new(wt)
    expect(applier.apply(old, [ good ], "t10_1")).to be_success
    expect(repo.rev_parse("t10_1")).not_to be_nil

    result = applier.apply(head, [ good ], "t10_1")

    expect(result).not_to be_success
    expect(repo.rev_parse("t10_1")).to be_nil

    expect(applier.apply(old, [ good ], "t10_2")).to be_success
    expect(repo.rev_parse("t10_2")).not_to be_nil
  end
end
