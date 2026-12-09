require "rails_helper"

RSpec.describe Triage::Visibility do
  let(:topic) { create(:topic) }
  let(:admin) { create(:user, admin: true) }
  let(:member) { create(:user) }

  def vis(user, for_topic = topic)
    described_class.new(for_topic, user)
  end

  def run_on(t = topic, age: 0, **attrs)
    create(:triage_run, topic: t, created_at: age.days.ago, **attrs)
  end

  def file_of(run, name)
    create(:triage_file, triage_run: run, name:, kind: Triage::Ingestor::KINDS.fetch(name, "log"))
  end

  def hold(t)
    create(:triage_hold, topic: t, reason: "security")
  end

  it "knows admins" do
    expect([ vis(nil).admin?, vis(member).admin?, vis(admin).admin? ]).to eq([ false, false, true ])
  end

  describe "#page_run" do
    it "shows the latest published run to everyone but admins, who get the latest done run" do
      old = run_on(age: 3)
      published = run_on(age: 2)
      held = run_on(age: 1, held: "security")
      run_on(status: "failed")

      expect(vis(nil).page_run).to eq(published)
      expect(vis(member).page_run).to eq(published)
      expect(vis(admin).page_run).to eq(held)
      expect(vis(member).page_run(old.id.to_s)).to eq(old)
    end

    it "shows a held-only thread to admins only" do
      held = run_on(held: "security")

      expect(vis(nil).page_run).to be_nil
      expect(vis(member).page_run).to be_nil
      expect(vis(admin).page_run).to eq(held)
    end

    it "selects an unpublished run by id for admins only" do
      run_on(age: 2)
      unpub = run_on(age: 1, held: "security")
      failed = run_on(status: "failed")

      expect(vis(nil).page_run(unpub.id)).to be_nil
      expect(vis(member).page_run(unpub.id)).to be_nil
      expect(vis(admin).page_run(unpub.id)).to eq(unpub)
      expect(vis(admin).page_run(failed.id)).to be_nil
    end

    it "serves a released held run to everyone" do
      released = run_on(held: "security", released_at: Time.current)

      expect(vis(nil).page_run).to eq(released)
    end

    it "never selects a run of another topic" do
      run_on
      other = run_on(create(:topic))

      expect(vis(nil).page_run(other.id)).to be_nil
      expect(vis(admin).page_run(other.id)).to be_nil
      expect(vis(nil).page_run("nope")).to be_nil
    end

    it "takes a run id only as a plain decimal" do
      current = run_on
      old = run_on(age: 1)

      expect(vis(nil).page_run(old.id.to_s)).to eq(old)
      expect(vis(nil).page_run("")).to eq(current)
      [ "#{old.id}abc", " #{old.id}", "-1", "0x#{old.id.to_s(16)}", {}, [ old.id ], "9" * 30 ].each do |id|
        expect(vis(admin).page_run(id)).to be_nil, "run id #{id.inspect}"
      end
    end
  end

  describe "#files_withheld?" do
    it "withholds the files of a thread under an active hold from non-admins only" do
      run = run_on
      patch = file_of(run, "test.patch")
      hold(topic)

      expect(vis(nil).files_withheld?(run)).to be(true)
      expect(vis(member).file_visible?(patch)).to be(false)
      expect(vis(admin).files_withheld?(run)).to be(false)
      expect(vis(admin).file_visible?(patch)).to be(true)
    end

    it "serves the files again once the hold is decided" do
      run = run_on
      patch = file_of(run, "test.patch")
      hold(topic).update!(decision: "cleared", decided_at: Time.current)

      expect(vis(nil).files_withheld?(run)).to be(false)
      expect(vis(nil).file_visible?(patch)).to be(true)
    end
  end

  describe "#test_source and #test_withheld?" do
    let(:owner) { create(:topic) }

    def reusing_run
      run_on(test_topic_id: owner.id)
    end

    it "is the run itself when it has a test.patch" do
      run = run_on
      file_of(run, "test.patch")

      expect(vis(nil).test_source(run)).to eq(run)
      expect(vis(nil).test_withheld?(run)).to be(false)
    end

    it "is the owner's latest done run with a test.patch for a reused test" do
      older = run_on(owner, age: 3)
      file_of(older, "test.patch")
      source = run_on(owner, age: 2)
      patch = file_of(source, "test.patch")
      run_on(owner, age: 1)
      file_of(run_on(owner, status: "failed"), "test.patch")
      run = reusing_run

      expect(vis(nil).test_source(run)).to eq(source)
      expect(vis(nil).test_withheld?(run)).to be(false)
      expect(vis(nil).file_visible?(patch)).to be(true)
      expect(vis(nil).file_visible?(older.files.sole)).to be(false)
    end

    it "is nil without any test" do
      expect(vis(nil).test_source(run_on)).to be_nil
      expect(vis(nil).test_withheld?(run_on)).to be(false)
      expect(vis(nil).test_source(reusing_run)).to be_nil
    end

    it "withholds a reused test while the owner thread is under a hold" do
      source = run_on(owner)
      patch = file_of(source, "test.patch")
      run = reusing_run
      hold(owner)

      expect(vis(nil).test_withheld?(run)).to be(true)
      expect(vis(member).file_visible?(patch)).to be(false)
      expect(vis(admin).test_withheld?(run)).to be(false)
      expect(vis(admin).file_visible?(patch)).to be(true)
    end

    it "withholds a reused test while the owner run is security-held and unreleased" do
      run_on(owner, age: 1).then { |r| file_of(r, "test.patch") }
      source = run_on(owner, held: "security")
      patch = file_of(source, "test.patch")
      run = reusing_run

      expect(vis(nil).test_source(run)).to eq(source)
      expect(vis(nil).test_withheld?(run)).to be(true)
      expect(vis(nil).file_visible?(patch)).to be(false)
      expect(vis(admin).file_visible?(patch)).to be(true)
    end

    it "withholds a reused test while the reusing thread is under a hold" do
      patch = file_of(run_on(owner), "test.patch")
      reusing_run
      hold(topic)

      expect(vis(nil).file_visible?(patch)).to be(false)
    end

    it "serves only the test files of the owner run" do
      source = run_on(owner)
      file_of(source, "test.patch")
      reusing_run
      names = %w[test.json debug.patch custom_builds.json logs/16-debug.txt]
      visible = names.index_with { |name| vis(nil).file_visible?(file_of(source, name)) }

      expect(visible).to eq("test.json" => false, "debug.patch" => false, "custom_builds.json" => false, "logs/16-debug.txt" => false)
      expect(names.map { |name| vis(admin).file_visible?(source.files.find_by(name:)) }).to eq([ true, true, false, false ])
    end

    it "does not serve an owner's test through a thread that only has unpublished reusing runs" do
      patch = file_of(run_on(owner), "test.patch")
      run_on(test_topic_id: owner.id, held: "security")

      expect(vis(nil).file_visible?(patch)).to be(false)
      expect(vis(admin).file_visible?(patch)).to be(true)
    end
  end

  describe "#file_visible?" do
    let(:run) { run_on }

    it "shows members only test.patch" do
      %w[test.patch test.json debug.patch custom_builds.json logs/16-debug.txt matrix.json].each { |n| file_of(run, n) }

      expect(run.files.select { |f| vis(member).file_visible?(f) }.map(&:name)).to eq([ "test.patch" ])
      expect(run.files.count { |f| vis(admin).file_visible?(f) }).to eq(6)
    end

    it "serves the agent logs, the matrix and the proofs to admins only" do
      names = Triage::Processor::Uploads::AGENT_LOGS + %w[matrix.json points.json bisect.json]
      files = names.map { |name| file_of(run, name) }

      expect(files.map { |f| vis(member).file_visible?(f) }).to all(be(false))
      expect(files.map { |f| vis(admin).file_visible?(f) }).to all(be(true))
    end

    it "serves the files of an unpublished run to admins only" do
      patch = file_of(run_on(held: "security"), "test.patch")

      expect(vis(member).file_visible?(patch)).to be(false)
      expect(vis(admin).file_visible?(patch)).to be(true)
    end

    it "serves the files of an earlier published run" do
      patch = file_of(run_on(age: 1), "test.patch")
      run

      expect(vis(nil).file_visible?(patch)).to be(true)
    end

    it "never serves a file of another topic's run" do
      patch = file_of(run_on(create(:topic)), "test.patch")

      expect(vis(nil).file_visible?(patch)).to be(false)
      expect(vis(admin).file_visible?(patch)).to be(false)
      expect(vis(admin).file_visible?(nil)).to be(false)
    end
  end

  describe "#link_visible? and #related_visible?" do
    let(:other) { create(:topic) }

    def link_to(t)
      create(:triage_link, pair: TriageLink.pair(topic.id, t.id))
    end

    it "shows a link to a thread with a public triage" do
      run_on(other)

      expect(vis(nil).link_visible?(link_to(other))).to be(true)
    end

    it "hides a link to a held thread from non-admins" do
      run_on(other)
      link = link_to(other)
      hold(other)

      expect(vis(member).link_visible?(link)).to be(false)
      expect(vis(admin).link_visible?(link)).to be(true)
    end

    it "hides a link made by a run that is not published from non-admins" do
      run_on(other)
      unpub = run_on(held: "security")
      link = link_to(other)
      link.update!(triage_run: unpub)

      expect(vis(nil).link_visible?(link)).to be(false)
      expect(vis(admin).link_visible?(link)).to be(true)

      unpub.update!(released_at: Time.current)
      expect(vis(nil).link_visible?(link.reload)).to be(true)
    end

    it "shows a link made by a published run" do
      run_on(other)
      link = link_to(other)
      link.update!(triage_run: run_on)

      expect(vis(nil).link_visible?(link)).to be(true)
    end

    it "hides the links of a thread under a hold from non-admins, a later held run may have made them" do
      run_on(other)
      link = link_to(other)
      hold(topic)

      expect(vis(nil).link_visible?(link)).to be(false)
      expect(vis(admin).link_visible?(link)).to be(true)
    end

    it "hides a link to a thread without a public triage from non-admins" do
      run_on(other, held: "security")
      link = link_to(other)

      expect(vis(nil).link_visible?(link)).to be(false)
      expect(vis(admin).link_visible?(link)).to be(true)
    end

    it "hides a link of other threads" do
      run_on(other)
      link = create(:triage_link, pair: TriageLink.pair(other.id, create(:topic).id))

      expect(vis(admin).link_visible?(link)).to be(false)
    end

    it "shows a related thread that exists and is not held" do
      held = create(:topic)
      hold(held)

      expect(vis(nil).related_visible?(other.id)).to be(true)
      expect(vis(nil).related_visible?(held.id)).to be(false)
      expect(vis(admin).related_visible?(held.id)).to be(true)
      expect(vis(admin).related_visible?(0)).to be(false)
    end

    it "checks the hold of the topic a related thread was merged into" do
      held = create(:topic)
      hold(held)
      merged = create(:topic, merged_into_topic: held)

      expect(vis(nil).related_visible?(merged.id)).to be(false)
    end
  end
end
