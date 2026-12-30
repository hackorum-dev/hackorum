require "rails_helper"

RSpec.describe PatchBranches::ApplyOne do
  include_context "git patch sandbox"

  def apply_one(force: false)
    described_class.new(repo: repo, worktree: worktree, force: force)
  end

  def branch_of(message)
    PatchBranch.find_by(message_id: message.id).branch_name
  end

  # commit content on a detached head, off master, then restore master
  def side_commit(from_sha, path, content)
    repo.run!("checkout", "--quiet", "--detach", from_sha)
    File.write(File.join(fixture.path, path), content)
    repo.run!("-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-aqm", "side")
    repo.rev_parse("HEAD").tap { repo.run!("checkout", "--quiet", "--force", "master") }
  end

  def ac_init(version)
    "AC_INIT([PostgreSQL], [#{version}], [pgsql-bugs@lists.postgresql.org])\n"
  end

  def capture_error
    begin
      yield
    rescue => e
      return e
    end
    raise "expected the block to raise"
  end

  # everything a bare master-attempt touch is allowed to move
  let(:volatile) do
    %w[last_master_apply_at master_apply_error master_apply_sha master_conflict_files updated_at]
  end

  it "records base metadata and a clean master apply outcome" do
    base, patch = patched(files: { "a.c" => "v1\n", "configure.ac" => ac_init("19devel") }, date: Time.current.iso8601)
    message = message_with_patch(patch)

    outcome, record = apply_one.call(message.id, master_sha: base)

    expect(outcome).to eq(:applied_on_master)
    expect(record).to eq(PatchBranch.find_by(message_id: message.id))
    expect(record.reload).to have_attributes(
      status: "applied", on_master: true, base_committed_at: be_within(1.minute).of(Time.current),
      base_commit_height: 1, last_master_apply_at: be_within(1.minute).of(Time.current),
      master_apply_error: nil, pg_major: 19)
  end

  it "promotes a legacy lineage-only row when CI applies the same content" do
    base, patch = patched
    message = message_with_patch(patch)
    apply_one.call(message.id, master_sha: base)
    PatchBranch.find_by(message_id: message.id).update_columns(lineage_only: true)
    FeedEvent.delete_all

    outcome, record = apply_one.call(message.id, master_sha: base)

    expect(outcome).to eq(:applied_on_master)
    expect(record.reload).to have_attributes(lineage_only: false, status: "applied")
    expect(FeedEvent.where(event_type: "branch.created", message_id: message.id).count).to eq(1)
  end

  it "does not let a master probe own a lineage-only row" do
    base, patch = patched
    message = message_with_patch(patch)
    create(:patch_branch, message: message, topic: message.topic, lineage_only: true, base_sha: base)

    outcome, = apply_one.call(message.id, master_sha: base, master_only: true)

    expect(outcome).to eq(:skipped)
    expect(PatchBranch.find_by(message_id: message.id).lineage_only).to be(true)
  end

  it "records the master failure and still applies on the detected base" do
    old_date = "2026-01-01T00:00:00+00:00"
    old, patch = patched(change: { "a.c" => "patched\n" }, date: old_date)
    master_sha = fixture.commit(subject: "newer", files: { "a.c" => "v2\n" }, date: "2026-01-05T00:00:00+00:00")
    message = message_with_patch(patch)
    message.update_column(:created_at, Time.zone.parse("2026-01-10T00:00:00+00:00"))

    outcome, = apply_one.call(message.id, master_sha: master_sha)

    expect(outcome).to eq(:applied_on_base)
    expect(PatchBranch.find_by(message_id: message.id)).to have_attributes(
      status: "applied", on_master: false, base_source: "history", master_apply_error: be_present,
      master_apply_sha: master_sha, master_conflict_files: [ "a.c" ],
      base_committed_at: Time.zone.parse(old_date), base_commit_height: 1,
      last_master_apply_at: be_within(1.minute).of(Time.current), pg_major: nil)
  end

  # a git-level refusal is not a conflict, so base detection must not be handed
  # a master failure that never happened - that is how an infra hiccup ends up
  # stored as "this patchset does not apply"
  it "writes no row when the master attempt fails for an infra reason" do
    base, patch = patched
    message = message_with_patch(patch)
    allow_any_instance_of(PatchBranches::Applier).to receive(:apply)
      .and_return(PatchBranches::Applier::Result.new(
        success: false, infra: true, conflict_files: [],
        output: "fatal: previous rebase directory /x/rebase-apply still exists but mbox given."))

    outcome, = apply_one.call(message.id, master_sha: base)

    expect(outcome).to eq(:infra_failed)
    expect(PatchBranch.count).to eq(0)
  end

  # an apply that changed nothing is not a patchset we can test: the branch would
  # carry an empty commit and CI would report it as a pass. Terminal, unlike a
  # conflict - no later master makes an unreadable patch readable.
  it "fails at empty when the patch applies without changing anything" do
    base = fixture.commit(subject: "base", files: { "a.c" => "line1\nline2\nline3\n" })
    message = message_with_patch(context_patch)

    outcome, record = apply_one.call(message.id, master_sha: base)

    expect(outcome).to eq(:empty_patchset)
    # no base detection either: an empty result is not a master conflict
    expect(record.reload).to have_attributes(
      status: "failed", failure_stage: "empty", failure_reason: a_string_including("unsupported patch format"),
      pushed_at: nil, master_apply_error: nil)
  end

  it "does not claim a master attempt when extraction fails before applying" do
    message = message_with_patch("screenshot.png", body: "png")
    master_sha = fixture.commit(subject: "base", files: { "a.c" => "v1\n" })

    outcome, record = apply_one.call(message.id, master_sha: master_sha)

    expect(outcome).to eq(:extract_failed)
    expect(record.reload).to have_attributes(status: "failed", failure_stage: "extract",
                                             last_master_apply_at: nil, master_apply_error: nil)
  end

  # extract and error never get as far as looking at a base, so nulling the
  # row's base columns destroys information the failure has no bearing on -
  # and leaves a row that once applied indistinguishable from one that never
  # had a base at all
  it "keeps the base metadata when extraction fails on a row that already applied" do
    base, patch = patched(date: Time.current.iso8601)
    message = message_with_patch(patch)
    expect(apply_one.call(message.id, master_sha: base).first).to eq(:applied_on_master)
    before = PatchBranch.find_by(message_id: message.id)

    allow_any_instance_of(PatchBranches::PatchsetExtractor).to receive(:extract)
      .and_raise(PatchBranches::PatchsetExtractor::Error, "no patch attachments")
    outcome, = apply_one.call(message.id, master_sha: base)

    expect(outcome).to eq(:extract_failed)
    expect(before.reload).to have_attributes(
      status: "failed", failure_stage: "extract",
      base_sha: base, base_source: "master", on_master: true,
      base_committed_at: be_present, base_commit_height: be_present
    )
  end

  it "keeps the base metadata when an apply crashes on a row that already applied" do
    base, patch = patched(date: Time.current.iso8601)
    message = message_with_patch(patch)
    expect(apply_one.call(message.id, master_sha: base).first).to eq(:applied_on_master)
    before = PatchBranch.find_by(message_id: message.id)

    one = apply_one(force: true)
    allow_any_instance_of(PatchBranches::Applier).to receive(:apply).and_raise("boom")
    error = capture_error { one.call(message.id, master_sha: base) }
    expect(one.persist_error(error)).to be_nil

    expect(before.reload).to have_attributes(
      status: "failed", failure_stage: "error",
      base_sha: base, base_committed_at: be_present
    )
  end

  it "skips an unchanged applied row and re-applies it with force" do
    base, patch = patched(date: Time.current.iso8601)
    message = message_with_patch(patch)
    apply_one.call(message.id, master_sha: base)
    PatchBranch.find_by(message_id: message.id).update!(attempted_at: 1.day.ago)

    expect(apply_one.call(message.id, master_sha: base).first).to eq(:skipped)
    expect(PatchBranch.find_by(message_id: message.id).attempted_at).to be < 1.hour.ago

    expect(apply_one(force: true).call(message.id, master_sha: base).first).to eq(:applied_on_master)
    expect(PatchBranch.find_by(message_id: message.id).attempted_at).to be_within(1.minute).of(Time.current)
  end

  it "records a base detection failure when no commit in history fits" do
    _old, patch = patched(change: { "a.c" => "patched\n" }, date: "2026-06-01T00:00:00+00:00")
    master_sha = fixture.commit(subject: "newer", files: { "a.c" => "v2\n" },
                                date: "2026-06-02T00:00:00+00:00")
    message = message_with_patch(patch)
    # submitted before every commit: no history window, no dated fallback
    message.update_column(:created_at, Time.zone.parse("2026-01-01T00:00:00+00:00"))

    outcome, record = apply_one.call(message.id, master_sha: master_sha)

    expect(outcome).to eq(:no_base)
    record.reload
    expect(record).to have_attributes(
      status: "failed", failure_stage: "base_detection", base_sha: nil, base_committed_at: nil,
      base_commit_height: nil, conflict_files: include("a.c"), master_apply_error: record.failure_reason,
      last_master_apply_at: be_within(1.minute).of(Time.current))
  end

  it "records an apply failure against the detected base" do
    old = fixture.commit(subject: "old", files: { "a.c" => "v1\n" }, date: "2026-06-01T00:00:00+00:00")
    side = side_commit(old, "a.c", "side\n")
    master_sha = fixture.commit(subject: "newer", files: { "a.c" => "v2\n" },
                                date: "2026-06-02T00:00:00+00:00")
    patch = generate_patch(fixture.path, side, "a.c", "sidepatch\n", @patch_dir)
    message = message_with_patch(patch)
    message.update_column(:created_at, Time.zone.parse("2026-06-03T00:00:00+00:00"))

    outcome, record = apply_one.call(message.id, master_sha: master_sha)

    expect(outcome).to eq(:apply_failed)
    expect(record.reload).to have_attributes(
      status: "failed", failure_stage: "apply", base_source: "submission_head", base_sha: master_sha,
      base_commit_height: 2, conflict_files: include("a.c"), master_apply_error: be_present)
  end

  it "records the detected base's major, not master's" do
    old, patch = patched(files: { "a.c" => "v1\n", "configure.ac" => ac_init("19devel") },
                         change: { "a.c" => "patched\n" }, date: "2026-01-01T00:00:00+00:00")
    master_sha = fixture.commit(subject: "newer", date: "2026-01-05T00:00:00+00:00",
                                files: { "a.c" => "v2\n", "configure.ac" => ac_init("20devel") })
    message = message_with_patch(patch)
    message.update_column(:created_at, Time.zone.parse("2026-01-10T00:00:00+00:00"))

    outcome, = apply_one.call(message.id, master_sha: master_sha)

    expect(outcome).to eq(:applied_on_base)
    expect(PatchBranch.find_by(message_id: message.id)).to have_attributes(base_sha: old, pg_major: 19)
  end

  describe "#persist_error" do
    def message_that_blows_up
      base, patch = patched
      allow_any_instance_of(PatchBranches::Applier).to receive(:apply).and_raise("boom")
      [ base, message_with_patch(patch) ]
    end

    it "writes the error row for a normal call and reports no save problem" do
      base, message = message_that_blows_up
      one = apply_one

      error = capture_error { one.call(message.id, master_sha: base) }

      expect(one.persist_error(error)).to be_nil
      expect(one.save_error).to be_nil
      expect(PatchBranch.find_by(message_id: message.id)).to have_attributes(
        status: "failed", failure_stage: "error", failure_reason: a_string_including("boom"))
    end

    it "returns the save error when the row itself cannot be written" do
      base, message = message_that_blows_up
      one = apply_one
      error = capture_error { one.call(message.id, master_sha: base) }
      allow_any_instance_of(PatchBranch).to receive(:save!)
        .and_raise(ActiveRecord::RecordNotUnique, "duplicate branch_name")

      expect(one.persist_error(error)).to be_a(ActiveRecord::RecordNotUnique)
      expect(one.save_error).to be_a(ActiveRecord::RecordNotUnique)
    end

    it "forgets the previous message, so a later failure cannot rewrite its row" do
      base, patch = patched
      message = message_with_patch(patch)
      one = apply_one
      expect(one.call(message.id, master_sha: base).first).to eq(:applied_on_master)
      before = PatchBranch.find_by(message_id: message.id).attributes

      error = capture_error { one.call(-1, master_sha: base) }

      expect(error).to be_a(ActiveRecord::RecordNotFound)
      expect(one.record).to be_nil
      expect(one.persist_error(error)).to be_nil
      expect(PatchBranch.find_by(message_id: message.id).attributes).to eq(before)
      expect(PatchBranch.count).to eq(1)
    end
  end

  describe "master_only" do
    def applied_on_old_base
      @old, patch = patched(files: { "a.c" => "v1\n", "configure.ac" => ac_init("19devel") },
                            change: { "a.c" => "patched\n" }, date: "2026-01-01T00:00:00+00:00")
      message = message_with_patch(patch)
      message.update_column(:created_at, Time.zone.parse("2026-01-10T00:00:00+00:00"))
      expect(apply_one.call(message.id, master_sha: @old).first).to eq(:applied_on_master)
      message
    end

    def unrelated_master
      fixture.commit(subject: "unrelated", files: { "b.c" => "other\n" }, date: "2026-02-01T00:00:00+00:00")
    end

    it "moves the branch and the row onto the new master when the patch still applies" do
      message = applied_on_old_base
      PatchBranch.find_by(message_id: message.id)
                 .update_columns(master_apply_sha: "0" * 40, master_apply_error: "old conflict",
                                 master_conflict_files: [ "a.c" ])
      new_master = unrelated_master

      outcome, record = apply_one.call(message.id, master_sha: new_master, master_only: true)

      expect(outcome).to eq(:applied_on_master)
      expect(record.reload).to have_attributes(
        on_master: true, base_sha: new_master, master_apply_sha: new_master, master_apply_error: nil,
        master_conflict_files: [], base_committed_at: Time.zone.parse("2026-02-01T00:00:00+00:00"),
        base_commit_height: 2, pg_major: 19)
      expect(repo.rev_parse("#{record.branch_name}~1")).to eq(new_master)
      expect(repo.rev_parse("rebase_probe_#{record.branch_name}")).to be_nil
    end

    # master_apply_sha is the whole point: master moves several times a day, so a
    # failure is only usable if it says which master it was against
    it "touches only the master attempt columns and the branch stays when the patch no longer applies" do
      message = applied_on_old_base
      branch = branch_of(message)
      before_sha = repo.rev_parse(branch)
      new_master = fixture.commit(subject: "conflicting", files: { "a.c" => "v2\n" },
                                  date: "2026-02-01T00:00:00+00:00")
      before = PatchBranch.find_by(message_id: message.id).attributes

      outcome, record = apply_one.call(message.id, master_sha: new_master, master_only: true)

      expect(outcome).to eq(:master_apply_failed)
      expect(record.reload.attributes.except(*volatile)).to eq(before.except(*volatile))
      expect(record).to have_attributes(
        master_apply_error: be_present, last_master_apply_at: be_within(1.minute).of(Time.current),
        master_apply_sha: new_master, master_conflict_files: [ "a.c" ], base_sha: @old)
      expect(repo.rev_parse(branch)).to eq(before_sha)
      expect(repo.rev_parse("rebase_probe_#{branch}")).to be_nil
    end

    it "keeps the row applied when the probe blows up mid-apply" do
      message = applied_on_old_base
      new_master = unrelated_master
      before = PatchBranch.find_by(message_id: message.id).attributes
      one = apply_one
      allow_any_instance_of(PatchBranches::Applier).to receive(:apply)
        .and_raise(PatchBranches::GitRepo::Error, "worktree gone")

      error = capture_error { one.call(message.id, master_sha: new_master, master_only: true) }

      expect(one.persist_error(error)).to be_nil
      record = PatchBranch.find_by(message_id: message.id)
      expect(record.attributes.except(*volatile)).to eq(before.except(*volatile))
      # a crash found out nothing about master, so the verdict columns keep what
      # the last real attempt left - here the old master it applied on, not the
      # one the probe died against. Only the throttle moves, or a patchset that
      # crashes the applier would be retried every cycle.
      expect(record).to have_attributes(
        status: "applied", failure_stage: nil, master_apply_error: nil, master_apply_sha: @old,
        last_master_apply_at: be_within(1.minute).of(Time.current))
    end

    it "keeps the row applied when extraction fails during a probe" do
      message = applied_on_old_base
      new_master = unrelated_master
      before = PatchBranch.find_by(message_id: message.id).attributes
      allow_any_instance_of(PatchBranches::PatchsetExtractor).to receive(:extract)
        .and_raise(PatchBranches::PatchsetExtractor::Error, "no patch attachments")

      outcome, record = apply_one.call(message.id, master_sha: new_master, master_only: true)

      expect(outcome).to eq(:extract_failed)
      expect(record.reload.attributes.except(*volatile)).to eq(before.except(*volatile))
      # same as a crash: not a master verdict, so master_apply_error stays clean
      expect(record).to have_attributes(status: "applied", failure_stage: nil, master_apply_error: nil,
                                        last_master_apply_at: be_within(1.minute).of(Time.current))
    end

    # the probe timestamp is the throttle: bumping it for a failure that never
    # tested the patch would park a healthy row for a day and record a conflict
    # it never had
    it "leaves the row completely alone when the probe fails for an infra reason" do
      message = applied_on_old_base
      new_master = unrelated_master
      before = PatchBranch.find_by(message_id: message.id).attributes
      allow_any_instance_of(PatchBranches::Applier).to receive(:apply)
        .and_return(PatchBranches::Applier::Result.new(
          success: false, infra: true, conflict_files: [],
          output: "fatal: previous rebase directory /x/rebase-apply still exists but mbox given."))

      outcome, record = apply_one.call(message.id, master_sha: new_master, master_only: true)

      expect(outcome).to eq(:infra_failed)
      expect(record.reload.attributes).to eq(before)
    end

    # a patchset that has been committed upstream applies empty on every master
    # from then on, so the probe has to retire the row rather than keep a pushed
    # branch whose CI verdict is about an empty commit
    it "retires the row when a probe applies empty on the new master" do
      message = applied_on_old_base
      allow_any_instance_of(PatchBranches::Applier).to receive(:apply)
        .and_return(PatchBranches::Applier::Result.new(
          success: false, empty: true, conflict_files: [],
          output: PatchBranches::Applier::ALREADY_IN_BASE))

      outcome, record = apply_one.call(message.id, master_sha: unrelated_master, master_only: true)

      expect(outcome).to eq(:empty_patchset)
      # the base metadata stays: it is what the branch out there was built on
      expect(record.reload).to have_attributes(
        status: "failed", failure_stage: "empty", failure_reason: a_string_including("already in the base"),
        base_sha: @old)
    end

    it "leaves everything alone when the row already sits on this master" do
      message = applied_on_old_base
      branch = branch_of(message)
      before_sha = repo.rev_parse(branch)
      before = PatchBranch.find_by(message_id: message.id).attributes

      outcome, = apply_one.call(message.id, master_sha: @old, master_only: true)

      expect(outcome).to eq(:already_current)
      expect(repo.rev_parse(branch)).to eq(before_sha)
      expect(PatchBranch.find_by(message_id: message.id).attributes).to eq(before)
    end

    it "skips a message with no row to rebase instead of writing a first version" do
      base, patch = patched
      message = message_with_patch(patch)

      outcome, record = apply_one.call(message.id, master_sha: base, master_only: true)

      expect(outcome).to eq(:skipped)
      expect(record).not_to be_persisted
      expect(PatchBranch.count).to eq(0)
    end

    it "probes an unchanged applied row that a normal call would skip" do
      message = applied_on_old_base
      new_master = unrelated_master

      expect(apply_one.call(message.id, master_sha: new_master).first).to eq(:skipped)
      expect(apply_one.call(message.id, master_sha: new_master, master_only: true).first)
        .to eq(:applied_on_master)
    end
  end

  describe "feed events" do
    def branch_events(message)
      FeedEvent.where(event_type: "branch.created", message_id: message.id)
    end

    it "records an applied branch once, however often it is re-applied or probed" do
      base, patch = patched
      message = message_with_patch(patch)

      _, record = apply_one.call(message.id, master_sha: base)

      event = branch_events(message).sole
      expect(event).to have_attributes(patch_branch_id: record.id, message_id: message.id,
                                       author_person_id: message.sender_person_id,
                                       occurred_at: record.reload.attempted_at)

      newer = fixture.commit(subject: "other", files: { "b.txt" => "x\n" })
      apply_one(force: true).call(message.id, master_sha: base)
      apply_one.call(message.id, master_sha: newer, master_only: true)

      expect(branch_events(message).pluck(:id)).to eq([ event.id ])
    end

    it "records a failed branch once" do
      _old, patch = patched(change: { "a.c" => "patched\n" }, date: "2026-06-01T00:00:00+00:00")
      master_sha = fixture.commit(subject: "newer", files: { "a.c" => "v2\n" },
                                  date: "2026-06-02T00:00:00+00:00")
      message = message_with_patch(patch)
      message.update_column(:created_at, Time.zone.parse("2026-01-01T00:00:00+00:00"))

      2.times { apply_one(force: true).call(message.id, master_sha: master_sha) }

      expect(PatchBranch.find_by(message_id: message.id).status).to eq("failed")
      expect(branch_events(message).count).to eq(1)
    end

    it "still writes the row when the recorder fails" do
      allow(FeedEvent).to receive(:insert_all).and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(Rails.logger).to receive(:warn)
      base, patch = patched

      outcome, = apply_one.call(message_with_patch(patch).id, master_sha: base)

      expect(outcome).to eq(:applied_on_master)
      expect(PatchBranch.sole.status).to eq("applied")
      expect(Rails.logger).to have_received(:warn).with(/branch\.created/)
    end
  end

  describe "interrupted attempts, resource errors, and metadata timeouts" do
    it "commits provisional interrupted_attempts before loading attachments and resets to 0 on completion" do
      base, patch = patched(date: Time.current.iso8601)
      message = message_with_patch(patch)
      observed_during_extract = nil

      allow_any_instance_of(PatchBranches::PatchsetExtractor).to receive(:extract).and_wrap_original do |orig, dir|
        row = PatchBranch.find_by(message_id: message.id)
        observed_during_extract = row&.attributes&.slice("status", "failure_stage", "interrupted_attempts", "lineage_only")
        expect(FeedEvent.where(event_type: "branch.created", message_id: message.id).count).to eq(0)
        orig.call(dir)
      end

      outcome, record = apply_one.call(message.id, master_sha: base)

      expect(observed_during_extract).to eq(
        "status" => "failed",
        "failure_stage" => "error",
        "interrupted_attempts" => 1,
        "lineage_only" => false
      )
      expect(outcome).to eq(:applied_on_master)
      expect(record.reload.interrupted_attempts).to eq(0)
      expect(FeedEvent.where(event_type: "branch.created", message_id: message.id).count).to eq(1)
    end

    it "restores a pre-existing lineage_only row on clean infra refusal" do
      base, patch = patched
      message = message_with_patch(patch)
      row = create(:patch_branch, message: message, topic: message.topic, lineage_only: true,
                                  status: "applied", branch_name: "t#{message.topic_id}_1")
      before = row.reload.attributes
      allow_any_instance_of(PatchBranches::Applier).to receive(:apply)
        .and_return(PatchBranches::Applier::Result.new(success: false, infra: true, conflict_files: [], output: "lock"))

      outcome, = apply_one.call(message.id, master_sha: base)

      expect(outcome).to eq(:infra_failed)
      expect(row.reload.attributes).to eq(before)
      expect(FeedEvent.where(event_type: "branch.created").count).to eq(0)
    end

    it "treats lock contention on the detected-base apply as an infra refusal and reverts provisional write" do
      old, patch = patched(change: { "a.c" => "patched\n" }, date: "2026-01-01T00:00:00+00:00")
      master_sha = fixture.commit(subject: "newer", files: { "a.c" => "v2\n" }, date: "2026-01-05T00:00:00+00:00")
      message = message_with_patch(patch)
      message.update_column(:created_at, Time.zone.parse("2026-01-10T00:00:00+00:00"))

      calls = 0
      allow_any_instance_of(PatchBranches::Applier).to receive(:apply).and_wrap_original do |orig, *args, **kw|
        calls += 1
        if calls == 2
          PatchBranches::Applier::Result.new(success: false, infra: true, conflict_files: [],
                                             output: "fatal: Unable to create 'index.lock': File exists.")
        else
          orig.call(*args, **kw)
        end
      end

      outcome, = apply_one.call(message.id, master_sha: master_sha)

      expect(old).to be_present
      expect(outcome).to eq(:infra_failed)
      expect(PatchBranch.find_by(message_id: message.id)).to be_nil
    end

    it "records terminal stage error without falling back to base detection on resource_error" do
      base, patch = patched
      message = message_with_patch(patch)
      allow_any_instance_of(PatchBranches::Applier).to receive(:apply)
        .and_return(PatchBranches::Applier::Result.new(
          success: false, resource_error: true, conflict_files: [], output: "written output limit exceeded"
        ))
      expect(PatchBranches::BaseCommitDetector).not_to receive(:new)

      outcome, record = apply_one.call(message.id, master_sha: base)

      expect(outcome).to eq(:apply_error)
      expect(record.reload).to have_attributes(
        status: "failed", failure_stage: "error", interrupted_attempts: 0,
        failure_reason: a_string_including("written output limit exceeded")
      )
    end

    it "keeps probe row intact when a metadata timeout occurs inside save" do
      old, patch = patched(files: { "a.c" => "v1\n" }, change: { "a.c" => "patched\n" },
                           date: "2026-01-01T00:00:00+00:00")
      message = message_with_patch(patch)
      expect(apply_one.call(message.id, master_sha: old).first).to eq(:applied_on_master)
      row = PatchBranch.find_by(message_id: message.id)
      row.update_columns(master_apply_error: "old error", master_apply_sha: "1" * 40)
      before = row.reload.attributes

      new_master = fixture.commit(subject: "unrelated", files: { "b.c" => "x\n" },
                                  date: "2026-02-01T00:00:00+00:00")
      allow(repo).to receive(:commit_time).with(new_master)
                                          .and_raise(PatchBranches::GitRepo::TimeoutError, "commit_time timed out")

      outcome, = apply_one.call(message.id, master_sha: new_master, master_only: true)

      expect(outcome).to eq(:master_apply_error)
      row.reload
      expect(row.attributes.except("last_master_apply_at", "updated_at"))
        .to eq(before.except("last_master_apply_at", "updated_at"))
      expect(row.interrupted_attempts).to eq(0)
      expect(row.last_master_apply_at).to be_within(1.minute).of(Time.current)
    end

    it "uses one cumulative binary total across bare diffs and MIME-encoded mail patches" do
      stub_const("PatchBranches::PatchsetExtractor::MAX_BINARY_PAYLOAD_BYTES", 500)
      base = fixture.commit(subject: "base", files: { "a.bin" => "", "b.bin" => "" })
      a, b = %w[a.bin b.bin].map { |f| generate_patch(fixture.path, base, f, "\0" * 300, @patch_dir, subject: f) }
      bare = "diff --git " + File.binread(a).split("diff --git ", 2).last
      headers, body = File.binread(b).split("\n\n", 2)
      mail = headers + "\nMIME-Version: 1.0\nContent-Transfer-Encoding: base64\n\n" + Base64.encode64(body)
      msg = message_with_patch(a, name: "0001-first.diff", body: bare)
      create(:attachment, message: msg, file_name: "0002-next.patch", body: Base64.encode64(mail))

      expect(apply_one.call(msg.id, master_sha: base).first).to eq(:apply_error)
    end

    it "marks worktree_unhealthy after the 180s message budget expires" do
      base, patch = patched
      msg = message_with_patch(patch)
      one = apply_one
      clock = 0.0
      allow(PatchBranches::GitRepo).to receive(:monotonic_now) { clock }
      allow(repo).to receive(:commit_time).and_wrap_original do |orig, sha|
        clock = 181.0
        orig.call(sha)
      end

      expect(one.call(msg.id, master_sha: base).first).to eq(:apply_error)
      expect(one.worktree_unhealthy?).to be(true)
    end

    it "does not let commit subjects mentioning out of memory or cannot lock ref spoof errors or infra refusals" do
      [ "Handle out of memory in libpq", "Document cannot lock ref errors" ].each do |subject|
        base = fixture.commit(subject: "base", files: { "a.c" => "v1\n" }, date: 3.days.ago.iso8601)
        patch = generate_patch(fixture.path, base, "a.c", "v2\n", @patch_dir, subject: subject)
        master = fixture.commit(subject: "moved", files: { "a.c" => "other\n" }, date: 1.hour.ago.iso8601)
        msg = message_with_patch(patch)
        msg.update_columns(created_at: 2.days.ago)

        outcome, = apply_one.call(msg.id, master_sha: master)
        expect(outcome).to eq(:applied_on_base), "unexpected outcome #{outcome} for subject #{subject.inspect}"
      end
    end

    it "does not loop at the head of the queue when a quoted path contains a newline spoofing lock stderr" do
      [ false, true ].each do |mail|
        path = 'x\nAnother git process seems to be running in this repository'
        master = fixture.commit(subject: "base #{mail}", files: { "a.c" => "v1\n" }, date: 3.days.ago.iso8601)
        body = "diff --git \"a/#{path}\" \"b/#{path}\"\nindex 1111111..2222222 100644\n" \
               "--- \"a/#{path}\"\n+++ \"b/#{path}\"\n@@ -1 +1 @@\n-one\n+two\n"
        if mail
          body = "From #{'a' * 40} Mon Sep 17 00:00:00 2001\nFrom: A <a@b.c>\n" \
                 "Date: Mon, 1 Dec 2025 00:00:00 +0000\nSubject: [PATCH] Fix\n\n---\n#{body}-- \n2.40\n"
        end
        msg = message_with_patch("unused", name: "nl_#{mail}.patch", body: body)
        msg.update_columns(is_patch_submission: true, created_at: 1.minute.ago)
        PatchCiRepoState.refresh!(master_sha: master, master_committed_at: 1.hour.ago, master_commit_height: 1)

        seen = 3.times.map do
          item = PatchCi::Planner.new.plan(limit: 5).find { |i| i.kind == :new_version && i.message.id == msg.id }
          item && apply_one.call(item.message.id, master_sha: master).first
        end
        expect(seen.compact.size).to eq(1), "mail=#{mail} looped with outcomes #{seen.inspect}"
      end
    end
  end
end
