require "rails_helper"

RSpec.describe "Topic triage page", type: :request do
  let(:topic) { create(:topic, title: "Crash in hash join") }
  let(:admin) { create(:user, admin: true) }
  let(:member) { create(:user) }
  let(:withheld) { "Files are not available at the moment." }

  let(:result) do
    {
      "verdict" => "confirmed_bug",
      "repro" => { "status" => "reproduced", "how" => "Ran the reporter's script.", "reason" => "Fails on assert." },
      "impact" => { "effect" => "wrong_results", "reach" => "ordinary", "level" => "high",
                    "production_effect" => "Release builds return wrong rows.", "rationale" => "Any join can hit it." },
      "hardening" => { "is" => false, "reason" => "" },
      "fix" => { "status" => "none_found", "commits" => [], "evidence" => "No commit touches this path." },
      "introduced_by" => { "sha" => "d9d873bac67", "version" => "16", "evidence" => "Bisected to the planner change." },
      "related" => [], "same_as" => [], "findings" => [],
      "summary" => "Hash join drops rows <script>alert(1)</script>"
    }
  end

  def run_on(t = topic, age: 0, **attrs)
    create(:triage_run, { topic: t, created_at: age.days.ago, model: "claude-opus-5-5", effort: "high" }.merge(attrs))
  end

  def file_of(run, name, body = "body of #{name}")
    create(:triage_file, triage_run: run, name:, body:, byte_size: body.bytesize, kind: Triage::Ingestor::KINDS.fetch(name, "log"))
  end

  def hold(t)
    create(:triage_hold, topic: t, reason: "security")
  end

  def published_run(t = topic, **attrs)
    run_on(t, **{ verdict: "confirmed_bug", repro_status: "reproduced", impact: "high", regression: true, has_test: true, result: }.merge(attrs))
  end

  describe "the page" do
    it "shows a published run to anonymous readers" do
      run = published_run
      %w[15 16 master].each do |v|
        create(:triage_check, triage_run: run, version: v, flavor: "debug", outcome: v == "15" ? "pass" : "fail", sha: "9526a19" + "0" * 33)
      end
      create(:triage_check, triage_run: run, version: "16", flavor: "release", outcome: "broken", custom: true)
      create(:triage_commit, triage_run: run, role: "introduced", sha: "d9d873bac67" + "0" * 29, version: "16", found_by: "bisect")
      %w[test.patch logs/16-debug.txt logs/agent-events.txt matrix.json].each { |n| file_of(run, n) }
      file_of(run, "custom_builds.json", [ { "base" => "17", "flavor" => "debug", "opts" => [ "--enable-injection-points" ],
                                             "patches" => [ "/job/debug.patch" ], "why" => "needs <injection> points", "ok" => true } ].to_json)

      get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
      body = response.body
      expect(body).to include("Crash in hash join", "run #{run.id}", "claude-opus-5-5-high")
      expect(body).to include("Reproduced - confirmed bug - impact high - regression - has test")
      expect(body).to include(">FAIL<", ">pass<", ">broken*<", "custom build")
      expect(body).to include("d9d873bac67", "16-debug.txt", "test.patch", file_topic_triage_path(topic, run.files.find_by(name: "test.patch")))
      expect(body).not_to include("agent-events", "matrix.json")
      expect(body).to include("master @ 9526a19")
      expect(body).to include("Ran the reporter", "Release builds return wrong rows.", "No commit touches this path.", "Bisected to the planner change.")
      expect(body).to include("Effect and reach", "Release builds", "Reproduction", "Fix")
      expect(body).to include("Custom builds", "17 debug, options --enable-injection-points, patches debug.patch", "needs &lt;injection&gt; points")
      expect(body).not_to include("/job/")
    end

    it "escapes everything that comes from the result" do
      published_run

      get topic_triage_path(topic)

      expect(response.body).to include("&lt;script&gt;alert(1)&lt;/script&gt;")
      expect(response.body).not_to include("<script>alert(1)")
    end

    it "answers 404 without a published run" do
      run_on(status: "failed")

      get topic_triage_path(topic)
      expect(response).to have_http_status(:not_found)

      get topic_triage_path(create(:topic))
      expect(response).to have_http_status(:not_found)
    end

    it "answers 404 for a held-only thread to everyone but admins" do
      run = published_run(held: "security")

      get topic_triage_path(topic)
      expect(response).to have_http_status(:not_found)

      sign_in_as(member)
      get topic_triage_path(topic)
      expect(response).to have_http_status(:not_found)

      sign_in_as(admin)
      get topic_triage_path(topic)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("held: security", "run #{run.id}")
    end

    it "shows admins a dry-held run with its banner and no banner on a public run" do
      published_run(age: 1)
      dry = published_run(held: "dry")
      sign_in_as(admin)

      get topic_triage_path(topic)
      expect(response.body).to include("held: dry run, not public", "run #{dry.id}")

      dry.update!(released_at: Time.current)
      get topic_triage_path(topic)
      expect(response.body).not_to include("held:")
    end

    it "renders a multi-report run with its findings and no matrix" do
      run_on(verdict: "multi_report", result: {
        "verdict" => "multi_report", "repro" => nil, "test" => nil,
        "fix" => { "status" => "none_found", "commits" => [], "evidence" => "" }, "introduced_by" => nil,
        "affected_versions" => [], "impact" => nil, "hardening" => { "is" => false, "reason" => "" },
        "regression" => false, "security" => { "is_security" => false }, "related" => [], "same_as" => [],
        "findings" => [ "VACUUM loops on <toast>", "pg_dump misses a grant" ], "summary" => "Several reports"
      })

      get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Findings", "VACUUM loops on &lt;toast&gt;", "pg_dump misses a grant", "Several reports")
      expect(response.body).not_to include("triage-matrix", "Reproduction")
    end

    it "renders a run without a result" do
      run_on(result: nil)

      get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
    end

    it "shows the hardening reason only for a hardening run" do
      reasoned = result.merge("hardening" => { "is" => false, "reason" => "Not reachable from SQL." })
      run = published_run(hardening: false, result: reasoned)

      get topic_triage_path(topic)
      expect(response.body).not_to include("<h2>Hardening</h2>", "Not reachable from SQL.")

      run.update!(hardening: true, result: reasoned.merge("hardening" => { "is" => true, "reason" => "Missing check on input." }))
      get topic_triage_path(topic)
      expect(response.body).to include("<h2>Hardening</h2>", "Missing check on input.")
    end

    it "links commits hackorum knows and shows others as plain shas" do
      run = published_run
      known = create(:commit)
      create(:triage_commit, triage_run: run, role: "fix", sha: known.sha, commit: known, found_by: "bisect")
      create(:triage_commit, triage_run: run, role: "introduced", sha: "e" * 40, version: "14")

      get topic_triage_path(topic)

      body = response.body
      expect(body).to include(%(href="https://github.com/postgres/postgres/commit/#{known.sha}"), "found by bisect")
      expect(body).to include("e" * 11, "found by agent")
      expect(body).not_to include("commit/#{'e' * 40}")
    end

    it "shows same-bug links and related threads only when the other thread is not held" do
      shown = create(:topic, title: "Public twin")
      held = create(:topic, title: "Held twin")
      [ shown, held ].each { |t| run_on(t) }
      hold(held)
      create(:triage_link, pair: [ topic.id, shown.id ].sort, evidence: "same_fix", source: "server")
      create(:triage_link, pair: [ topic.id, held.id ].sort, evidence: "same_test")
      related = [ { "topic_id" => shown.id, "relation" => "has_fix", "evidence" => "same <area>" },
                  { "topic_id" => held.id, "relation" => "duplicate", "evidence" => "held evidence" } ]
      published_run(result: result.merge("related" => related))

      get topic_triage_path(topic)
      expect(response.body).to include("Same bug as", "Public twin", "same fix", "Related threads", "has fix", "same &lt;area&gt;")
      expect(response.body).not_to include("Held twin", "held evidence")

      sign_in_as(admin)
      get topic_triage_path(topic)
      expect(response.body).to include("Public twin", "Held twin", "held evidence", "not public")
    end

    it "lists earlier published runs for readers and every run for admins" do
      old = published_run(age: 3)
      dry = published_run(age: 2, held: "dry")
      failed = run_on(age: 1, status: "failed")
      current = published_run

      get topic_triage_path(topic)
      expect(response.body).to include(topic_triage_path(topic, run: old.id))
      expect(response.body).not_to match(/run #{dry.id}\b|run #{failed.id}\b/)

      sign_in_as(admin)
      get topic_triage_path(topic)
      expect(response.body).to include("run #{current.id}", topic_triage_path(topic, run: dry.id), "run #{failed.id}", "failed")
      expect(response.body).not_to include(topic_triage_path(topic, run: failed.id))
      expect(response.body).to include("Other runs")
    end
  end

  describe "admin section" do
    let(:twin) { create(:topic, title: "Public twin") }
    let(:fix) { create(:commit, subject: "Fix hash join rows") }
    let(:trailer) { create(:commit, subject: "Trailer commit") }

    def admin_setup
      published_run(twin)
      create(:triage_link, pair: [ topic.id, twin.id ].sort)
      CommitTopic.create!(commit: fix, topic:, source: "triage", confidence: 1.0)
      CommitTopic.create!(commit: trailer, topic:, source: "trailer", confidence: 1.0)
      run_on(age: 1, status: "failed")
    end

    it "is invisible to readers" do
      admin_setup
      run = published_run

      [ nil, member ].each do |user|
        sign_in_as(user) if user
        get topic_triage_path(topic)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Public twin")
        expect(response.body).not_to include("/admin", "Re-queue", "Remove", "Commit links", "Fix hash join rows", "run page")
        expect(response.body).not_to include(admin_triage_run_path(run))
      end
    end

    it "gives admins the run pages, re-queue and the removal of links and triage commit links" do
      failed = admin_setup
      run = published_run

      sign_in_as(admin)
      get topic_triage_path(topic)

      body = response.body
      expect(body).to include(%(href="#{admin_triage_run_path(run)}"), %(href="#{admin_triage_run_path(failed)}"), requeue_admin_triage_run_path(run))
      expect(body).to include(link_admin_triage_dismissals_path, %(name="other_topic_id" value="#{twin.id}"))
      expect(body).to include(commit_admin_triage_dismissals_path, %(name="commit_id" value="#{fix.id}"), "Fix hash join rows")
      expect(body).not_to include(%(name="commit_id" value="#{trailer.id}"), "Trailer commit")
      expect(body).not_to include(release_admin_triage_run_path(run), admin_triage_holds_path)
    end

    it "offers the release of a dry run while the thread has no active hold" do
      dry = published_run(held: "dry")
      sign_in_as(admin)

      get topic_triage_path(topic)
      expect(response.body).to include(release_admin_triage_run_path(dry))

      hold(topic)
      get topic_triage_path(topic)
      expect(response.body).not_to include(release_admin_triage_run_path(dry))
      expect(response.body).to include(admin_triage_holds_path)
    end
  end

  describe "?run=" do
    let!(:old) { published_run(age: 3) }
    let!(:dry) { published_run(age: 2, held: "dry") }
    let!(:failed) { run_on(age: 1, status: "failed") }
    let!(:current) { published_run }

    it "selects an earlier published run for anyone" do
      get topic_triage_path(topic, run: old.id)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("run #{old.id}")
    end

    it "answers 404 for a run the reader may not see, with no fallback" do
      [ dry.id, failed.id, run_on(create(:topic)).id, "junk", "#{old.id}x" ].each do |id|
        get topic_triage_path(topic, run: id)
        expect(response).to have_http_status(:not_found), "run=#{id}"
      end

      get topic_triage_path(topic), params: { run: { id: old.id } }
      expect(response).to have_http_status(:not_found)
    end

    it "lets admins select any done run of the topic" do
      sign_in_as(admin)

      get topic_triage_path(topic, run: dry.id)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("held: dry run, not public")

      get topic_triage_path(topic, run: failed.id)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "merged topics" do
    let(:target) { create(:topic) }

    before { topic.update!(merged_into_topic: target) }

    it "redirects the page to the final topic's page" do
      get topic_triage_path(topic, run: 7)

      expect(response).to have_http_status(:moved_permanently)
      expect(response).to redirect_to(topic_triage_path(target, run: 7))
    end

    it "redirects a file to the same file of the final topic" do
      get file_topic_triage_path(topic, 12)

      expect(response).to have_http_status(:moved_permanently)
      expect(response).to redirect_to(file_topic_triage_path(target, 12))
    end
  end

  describe "files" do
    it "serves a public file as a plain text attachment" do
      run = published_run
      patch = file_of(run, "test.patch", "diff --git a/x b/x\n")
      log = file_of(run, "logs/16-debug.txt", "<html>not html</html>")

      get file_topic_triage_path(topic, patch)

      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("text/plain")
      expect(response.headers["Content-Type"]).to include("charset=utf-8")
      expect(response.headers["Content-Disposition"]).to start_with("attachment").and include('filename="test.patch"')
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.body).to eq("diff --git a/x b/x\n")

      get file_topic_triage_path(topic, log)
      expect(response.media_type).to eq("text/plain")
      expect(response.headers["Content-Disposition"]).to include('filename="16-debug.txt"')
      expect(response.body).to eq("<html>not html</html>")
    end

    it "serves the agent logs and the proofs to admins only" do
      run = published_run
      files = %w[logs/agent-events.txt logs/agent-stderr.txt logs/proxy.txt matrix.json points.json bisect.json].map { |n| file_of(run, n) }

      files.each do |f|
        get file_topic_triage_path(topic, f)
        expect(response).to have_http_status(:not_found), f.name
      end

      sign_in_as(member)
      get file_topic_triage_path(topic, files.first)
      expect(response).to have_http_status(:not_found)

      sign_in_as(admin)
      files.each do |f|
        get file_topic_triage_path(topic, f)
        expect(response).to have_http_status(:ok), f.name
      end
    end

    it "answers 404 for a file of another topic's run, admins included" do
      published_run
      other = file_of(run_on(create(:topic)), "test.patch")

      get file_topic_triage_path(topic, other)
      expect(response).to have_http_status(:not_found)

      sign_in_as(admin)
      get file_topic_triage_path(topic, other)
      expect(response).to have_http_status(:not_found)
    end

    it "answers 404 for files of an unpublished run and unknown ids" do
      published_run(age: 1)
      dry_patch = file_of(published_run(held: "dry"), "test.patch")
      failed_patch = file_of(run_on(status: "failed"), "test.patch")

      [ dry_patch.id, failed_patch.id, 0, "junk", "9" * 30 ].each do |id|
        get file_topic_triage_path(topic, id)
        expect(response).to have_http_status(:not_found), "file #{id}"
      end

      sign_in_as(admin)
      get file_topic_triage_path(topic, dry_patch)
      expect(response).to have_http_status(:ok)
    end

    it "withholds every file of a thread under an active hold, the page stays" do
      run = published_run
      patch = file_of(run, "test.patch")
      log = file_of(run, "logs/16-debug.txt")
      create(:triage_check, triage_run: run, version: "16", outcome: "fail")
      hold(topic)

      [ patch, log ].each do |f|
        get file_topic_triage_path(topic, f)
        expect(response).to have_http_status(:not_found)
      end

      get topic_triage_path(topic)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(withheld, ">FAIL<", "Ran the reporter")
      expect(response.body).not_to include(file_topic_triage_path(topic, patch))
      expect(response.body).not_to match(/withheld|active hold|reviewed/i)

      sign_in_as(admin)
      get file_topic_triage_path(topic, patch)
      expect(response).to have_http_status(:ok)
      get topic_triage_path(topic)
      expect(response.body).to include("Files withheld: the thread has an active hold.", file_topic_triage_path(topic, patch))
    end

    describe "a reused test" do
      let(:owner) { create(:topic, title: "Original report") }
      let!(:owner_patch) { file_of(published_run(owner), "test.patch") }
      let!(:run) { published_run(test_topic_id: owner.id) }

      it "is served from the owner's run and named on the page" do
        get topic_triage_path(topic)
        expect(response.body).to include("test from thread", "Original report", file_topic_triage_path(topic, owner_patch))

        get file_topic_triage_path(topic, owner_patch)
        expect(response).to have_http_status(:ok)
        expect(response.body).to eq("body of test.patch")
      end

      it "never serves another file of the owner's run through this thread" do
        owner_log = file_of(owner_patch.triage_run, "logs/16-debug.txt")

        get file_topic_triage_path(topic, owner_log)
        expect(response).to have_http_status(:not_found)

        sign_in_as(admin)
        get file_topic_triage_path(topic, owner_log)
        expect(response).to have_http_status(:not_found)
      end

      it "is withheld while the owner thread is under a hold" do
        hold(owner)

        get file_topic_triage_path(topic, owner_patch)
        expect(response).to have_http_status(:not_found)

        get topic_triage_path(topic)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include(withheld)
        expect(response.body).not_to include("Original report", file_topic_triage_path(topic, owner_patch))
        expect(response.body).not_to match(/withheld|active hold|reviewed/i)

        sign_in_as(admin)
        get topic_triage_path(topic)
        expect(response.body).to include("Test withheld")
      end
    end
  end
end
