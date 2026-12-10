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

      frame_get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
      body = response.body
      expect(body).to include('id="topic-triage-modal"', "LLM run ##{run.id} - claude-opus-5-5, high effort")
      expect(body).to include("confirmed bug", "regression in 16 - reproduced - has test")
      expect(body).to include(">FAIL<", ">pass<", ">broken*<", "custom build")
      expect(body).to include("d9d873bac67", "triage-#{topic.id}-test.patch", file_topic_triage_path(topic, run.files.find_by(name: "test.patch")))
      expect(body).not_to include("agent-events", "matrix.json", "16-debug.txt", "logs/", "Other runs")
      expect(body).to include("master @ 9526a19")
      expect(body).to include("Ran the reporter", "Release builds return wrong rows.", "No commit touches this path.", "Bisected to the planner change.")
      expect(body).to include("Summary", "Reproduction", "Why this impact", "Commits")
      expect(body).not_to include("Custom builds", "injection", "/job/", "admin run page")
    end

    it "shows custom builds to admins" do
      run = published_run
      file_of(run, "custom_builds.json", [ { "base" => "17", "flavor" => "debug", "opts" => [ "--enable-injection-points" ],
                                             "patches" => [ "/job/debug.patch" ], "why" => "needs <injection> points", "ok" => true } ].to_json)
      sign_in_as(admin)

      frame_get topic_triage_path(topic)

      expect(response.body).to include("Custom builds", "17 debug, options --enable-injection-points, patches debug.patch", "needs &lt;injection&gt; points")
      expect(response.body).not_to include("/job/")
    end

    it "escapes everything that comes from the result" do
      published_run

      frame_get topic_triage_path(topic)

      expect(response.body).to include("&lt;script&gt;alert(1)&lt;/script&gt;")
      expect(response.body).not_to include("<script>alert(1)")
    end

    it "answers 404 without a published run" do
      run_on(status: "failed")

      frame_get topic_triage_path(topic)
      expect(response).to have_http_status(:not_found)

      frame_get topic_triage_path(create(:topic))
      expect(response).to have_http_status(:not_found)
    end

    it "answers 404 for a held-only thread to everyone but admins" do
      run = published_run(held: "security")

      frame_get topic_triage_path(topic)
      expect(response).to have_http_status(:not_found)

      sign_in_as(member)
      frame_get topic_triage_path(topic)
      expect(response).to have_http_status(:not_found)

      sign_in_as(admin)
      frame_get topic_triage_path(topic)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("held: security", "run ##{run.id}")
    end

    it "renders a multi-report run with its findings and no matrix" do
      run_on(verdict: "multi_report", result: {
        "verdict" => "multi_report", "repro" => nil, "test" => nil,
        "fix" => { "status" => "none_found", "commits" => [], "evidence" => "" }, "introduced_by" => nil,
        "affected_versions" => [], "impact" => nil, "hardening" => { "is" => false, "reason" => "" },
        "regression" => false, "security" => { "is_security" => false }, "related" => [], "same_as" => [],
        "findings" => [ "VACUUM loops on <toast>", "pg_dump misses a grant" ], "summary" => "Several reports"
      })

      frame_get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Findings", "VACUUM loops on &lt;toast&gt;", "pg_dump misses a grant", "Several reports")
      expect(response.body).not_to include("triage-matrix", ">Reproduction<")
    end

    it "renders a run without a result" do
      run_on(result: nil)

      frame_get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
    end

    it "shows the hardening reason only for a hardening run" do
      reasoned = result.merge("hardening" => { "is" => false, "reason" => "Not reachable from SQL." })
      run = published_run(hardening: false, result: reasoned)

      frame_get topic_triage_path(topic)
      expect(response.body).not_to include(">Hardening<", "Not reachable from SQL.")

      run.update!(hardening: true, result: reasoned.merge("hardening" => { "is" => true, "reason" => "Missing check on input." }))
      frame_get topic_triage_path(topic)
      expect(response.body).to include(">Hardening<", "Missing check on input.")
    end

    it "links commits hackorum knows and shows others as plain shas" do
      run = published_run
      known = create(:commit)
      create(:triage_commit, triage_run: run, role: "fix", sha: known.sha, commit: known, found_by: "bisect")
      create(:triage_commit, triage_run: run, role: "introduced", sha: "e" * 40, version: "14")

      frame_get topic_triage_path(topic)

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

      frame_get topic_triage_path(topic)
      expect(response.body).to include("Linked bugs", "Public twin", "same fix", "Suggested by the LLM", "has fix", "same &lt;area&gt;")
      expect(response.body).not_to include("Held twin", "held evidence")

      sign_in_as(admin)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("Public twin", "Held twin", "held evidence", "not public")
    end

    it "lists no other runs, admins get the run page link" do
      old = published_run(age: 3)
      current = published_run

      frame_get topic_triage_path(topic)
      expect(response.body).not_to include(topic_triage_path(topic, run: old.id), "Other runs", "admin run page")

      sign_in_as(admin)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("admin run page", admin_triage_run_path(current))
      expect(response.body).not_to include("Other runs", admin_triage_run_path(old))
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
        frame_get topic_triage_path(topic)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Public twin")
        expect(response.body).not_to include("/admin", "Re-queue", "Remove", "Commit links", "Fix hash join rows", "run page")
        expect(response.body).not_to include(admin_triage_run_path(run))
      end
    end

    it "gives admins the run pages, re-queue and the removal of triage commit links" do
      failed = admin_setup
      run = published_run

      sign_in_as(admin)
      frame_get topic_triage_path(topic)

      body = response.body
      expect(body).to include(%(href="#{admin_triage_run_path(run)}"), requeue_admin_triage_run_path(run))
      expect(body).not_to include(admin_triage_run_path(failed))
      expect(body).not_to include(link_admin_triage_dismissals_path, "Remove link")
      expect(body).to include(commit_admin_triage_dismissals_path, %(name="commit_id" value="#{fix.id}"), "Fix hash join rows")
      expect(body).not_to include(%(name="commit_id" value="#{trailer.id}"), "Trailer commit")
      expect(body).not_to include(admin_triage_holds_path)
    end
  end

  describe "linked bugs" do
    let(:twin) { create(:topic, title: "Public twin") }
    let!(:state) { create(:bug_state, topic: topic, triage_run: published_run) }

    before { create(:triage_link, pair: [ topic.id, twin.id ].sort) }

    it "gives admins the remove act but no hard remove" do
      sign_in_as(admin)
      frame_get topic_triage_path(topic)

      expect(response.body).to include(unlink_topic_bug_review_path(topic))
      expect(response.body).not_to include("Remove link", link_admin_triage_dismissals_path)
    end

    it "offers a link form with search and both relations" do
      sign_in_as(member)
      frame_get topic_triage_path(topic)

      page = Nokogiri::HTML(response.body)
      form = page.at_css("details.triage-link-add form[action='#{link_topic_bug_review_path(topic)}']")
      expect(page.at_css("details.triage-link-add > summary").text).to include("Link a thread")
      expect(form["data-turbo-frame"]).to eq(TopicTriagesController::FRAME)
      expect(form.at_css("input[name=lock_version]")["value"]).to eq(state.lock_version.to_s)
      expect(form.at_css("[data-controller~=autocomplete]")["data-autocomplete-url-value"]).to eq(threads_bugs_path(exclude: topic.id))
      query = form.at_css("input[name=other_topic_query]")
      expect(query["placeholder"]).to eq("Thread title, id or link")
      expect(query["data-autocomplete-target"]).to eq("input")
      expect(form.at_css("input[type=hidden][name=other_topic_id]")["data-autocomplete-target"]).to eq("value")
      expect(form.css("button[name=relation], input[type=submit][name=relation]").map { |b| b["value"] }).to eq(%w[same_bug fix_together])
    end
  end

  describe "?run=" do
    let!(:old) { published_run(age: 3) }
    let!(:unpub) { published_run(age: 2, held: "security") }
    let!(:failed) { run_on(age: 1, status: "failed") }
    let!(:current) { published_run }

    it "selects an earlier published run for anyone" do
      frame_get topic_triage_path(topic, run: old.id)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("run ##{old.id}")
    end

    it "answers 404 for a run the reader may not see, with no fallback" do
      [ unpub.id, failed.id, run_on(create(:topic)).id, "junk", "#{old.id}x" ].each do |id|
        frame_get topic_triage_path(topic, run: id)
        expect(response).to have_http_status(:not_found), "run=#{id}"
      end

      frame_get topic_triage_path(topic), params: { run: { id: old.id } }
      expect(response).to have_http_status(:not_found)
    end

    it "lets admins select any done run of the topic" do
      sign_in_as(admin)

      frame_get topic_triage_path(topic, run: unpub.id)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("held: security")

      frame_get topic_triage_path(topic, run: failed.id)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "merged topics" do
    let(:target) { create(:topic) }

    before { topic.update!(merged_into_topic: target) }

    it "redirects the frame to the final topic's frame" do
      frame_get topic_triage_path(topic, run: 7)

      expect(response).to have_http_status(:moved_permanently)
      expect(response).to redirect_to(topic_triage_path(target, run: 7))
    end

    it "redirects a direct visit to the final topic page with the dialog open" do
      get topic_triage_path(topic, run: 7)

      expect(response).to redirect_to(topic_path(target, triage: "7"))
    end

    it "redirects a file to the same file of the final topic" do
      get file_topic_triage_path(topic, 12)

      expect(response).to have_http_status(:moved_permanently)
      expect(response).to redirect_to(file_topic_triage_path(target, 12))
    end
  end

  describe "the test.patch viewer" do
    let!(:run) { published_run }
    let!(:patch) { file_of(run, "test.patch", "--- a/x\n+++ b/x\n-old\n+new\n+more\n") }
    let(:name) { "triage-#{topic.id}-test.patch" }

    it "shows the row, stats and a lazy frame" do
      frame_get topic_triage_path(topic)

      body = response.body
      expect(body).to include("details", "attachment-info", name, "Download", "patchset-added", "+2", "-1")
      expect(body).to include('id="triage-test-patch-%d"' % patch.id, test_patch_topic_triage_path(topic, patch), 'loading="lazy"')
    end

    it "serves the patch in the lazy frame" do
      get test_patch_topic_triage_path(topic, patch), headers: { "Turbo-Frame" => "triage-test-patch-#{patch.id}" }

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('id="triage-test-patch-%d"' % patch.id, 'data-controller="diff-highlight"', "+more")
      expect(response.body).to match(/<pre class="attachment-content">\s*<code[^>]*data-controller="diff-highlight"/)
    end

    it "downloads under the topic-specific name" do
      get file_topic_triage_path(topic, patch)

      expect(response.headers["Content-Disposition"]).to include(%(filename="#{name}"))
    end

    it "does not serve other files through the frame action" do
      log = file_of(run, "logs/16-debug.txt")
      get test_patch_topic_triage_path(topic, log), headers: { "Turbo-Frame" => "x" }

      expect(response).to have_http_status(:not_found)
    end

    it "404s for a held run" do
      hold(topic)
      get test_patch_topic_triage_path(topic, patch), headers: { "Turbo-Frame" => "x" }

      expect(response).to have_http_status(:not_found)
    end

    it "serves a held run to an admin" do
      hold(topic)
      sign_in_as(admin)
      get test_patch_topic_triage_path(topic, patch), headers: { "Turbo-Frame" => "x" }

      expect(response).to have_http_status(:ok)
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
      expect(response.headers["Content-Disposition"]).to start_with("attachment").and include(%(filename="triage-#{topic.id}-test.patch"))
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.body).to eq("diff --git a/x b/x\n")

      get file_topic_triage_path(topic, log)
      expect(response).to have_http_status(:not_found)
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
      unpub_patch = file_of(published_run(held: "security"), "test.patch")
      failed_patch = file_of(run_on(status: "failed"), "test.patch")

      [ unpub_patch.id, failed_patch.id, 0, "junk", "9" * 30 ].each do |id|
        get file_topic_triage_path(topic, id)
        expect(response).to have_http_status(:not_found), "file #{id}"
      end

      sign_in_as(admin)
      get file_topic_triage_path(topic, unpub_patch)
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

      frame_get topic_triage_path(topic)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(withheld, ">FAIL<", "Ran the reporter")
      expect(response.body).not_to include(file_topic_triage_path(topic, patch))
      expect(response.body).not_to match(/withheld|active hold|reviewed/i)

      sign_in_as(admin)
      get file_topic_triage_path(topic, patch)
      expect(response).to have_http_status(:ok)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("Files withheld: the thread has an active hold.", file_topic_triage_path(topic, patch))
    end

    describe "a reused test" do
      let(:owner) { create(:topic, title: "Original report") }
      let!(:owner_patch) { file_of(published_run(owner), "test.patch") }
      let!(:run) { published_run(test_topic_id: owner.id) }

      it "is served from the owner's run and named on the page" do
        frame_get topic_triage_path(topic)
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

        frame_get topic_triage_path(topic)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include(withheld)
        expect(response.body).not_to include("Original report", file_topic_triage_path(topic, owner_patch))
        expect(response.body).not_to match(/withheld|active hold|reviewed/i)

        sign_in_as(admin)
        frame_get topic_triage_path(topic)
        expect(response.body).to include("Test withheld")
      end
    end
  end

  describe "direct visits" do
    it "redirect to the topic page with the dialog open" do
      run = published_run

      get topic_triage_path(topic)
      expect(response).to redirect_to(topic_path(topic, triage: "open"))

      get topic_triage_path(topic, run: run.id)
      expect(response).to redirect_to(topic_path(topic, triage: run.id.to_s))
    end

    it "keep the flash for the topic page" do
      published_run
      sign_in_as(member)
      state = create(:bug_state, topic: topic, triage_run: TriageRun.last)

      post agree_topic_bug_review_path(topic), params: { lock_version: state.lock_version }
      follow_redirect!
      expect(response).to redirect_to(topic_path(topic, triage: "open"))
      follow_redirect!
      expect(response.body).to include("Agreed")
    end
  end

  describe "the dialog" do
    let!(:run) { published_run }
    let!(:state) { create(:bug_state, topic: topic, triage_run: run, impact: "high", effect: "wrong_results", affected_versions: %w[16 17], summary: "Edited summary text", impact_note: "Edited impact note") }

    it "shows one classification row, the main column and the side column" do
      file_of(run, "test.patch")
      file_of(run, "logs/16-debug.txt")
      group = create(:feature_group, name: "Executor")
      FeatureGroupTopic.create!(topic:, feature_group: group, source: "llm")

      frame_get topic_triage_path(topic)

      body = response.body
      html = Nokogiri::HTML(body)
      row = html.at_css(".triage-classif")
      expect(row.text).to include("confirmed bug", "high", "wrong results", "16, 17", "Executor", "LLM triage, not checked yet")
      expect(html.css(".triage-classif").size).to eq(1)
      expect(body).to include("Edited summary text", "Edited impact note", "triage-#{topic.id}-test.patch")
      expect(body).not_to include("Hash join drops rows", "Other runs", "16-debug.txt", "<footer")
      expect(html.at_css(".triage-side").text).to include("Thread", "History", "LLM triage, run ##{run.id}")
    end

    it "shows area and group for a child group" do
      area = create(:feature_group, name: "Executor area", area: true)
      FeatureGroupTopic.create!(topic:, feature_group: create(:feature_group, name: "Hash joins", parent: area), source: "llm")

      frame_get topic_triage_path(topic)

      expect(Nokogiri::HTML(response.body).at_css(".triage-classif").text).to include("Executor area \u203a Hash joins")
    end

    it "dialog without facts" do
      frame_get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Thread facts are not computed yet.")
    end

    it "shows the thread facts with the commitfest entry" do
      create(:bug_thread, topic:, has_replies: true, has_patch: true, in_commitfest: true, fixed_at: Time.zone.local(2026, 3, 4))
      cf = create(:commitfest_patch, external_id: 4242, title: "Fix hash join")
      create(:commitfest_patch_topic, commitfest_patch: cf, topic:)

      frame_get topic_triage_path(topic)

      side = Nokogiri::HTML(response.body).at_css(".triage-thread").text
      expect(side).to include("Replies", "yes", "Patch posted", "Commitfest", "Fix commit", "4 Mar 2026")
      expect(response.body).to include("https://commitfest.postgresql.org/patch/4242/")
      expect(side).not_to include("not computed")
    end

    it "hides thread facts of a held thread from members" do
      held_run = published_run(held: "security", created_at: 1.hour.from_now)
      state.update!(triage_run: held_run)
      commit = create(:commit, committed_at: Time.zone.local(2026, 3, 4))
      create(:triage_commit, triage_run: held_run, commit:, role: "fix")
      Bugs::ThreadFacts.rebuild!
      hold(topic)
      expect(BugThread.find_by(topic_id: topic.id).fixed_at).to be_present

      sign_in_as(member)
      frame_get topic_triage_path(topic)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Thread facts are not available.", "LLM run ##{run.id}")
      expect(response.body).not_to include("4 Mar 2026", "not computed")

      sign_in_as(admin)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("4 Mar 2026")
    end

    it "gives members the forms aimed at the frame" do
      sign_in_as(member)
      frame_get topic_triage_path(topic)

      html = Nokogiri::HTML(response.body)
      forms = html.css("form")
      expect(forms).not_to be_empty
      expect(forms.map { |f| f["data-turbo-frame"] }.uniq).to eq([ "topic-triage-modal" ])
      edit = html.at_css("form.bug-form")
      expect(edit.at_css("select[name='bug[verdict]']")).to be_present
      expect(edit.at_css("select[name='feature_group']")).to be_nil
      expect(edit.at_css("[data-controller='autocomplete'] input[name='feature_group_name'][data-autocomplete-target='input']")).to be_present
      expect(edit.at_css("[data-controller='autocomplete'] input[type=hidden][name='feature_group'][data-autocomplete-target='value']")).to be_present
      expect(edit.at_css("[data-controller='autocomplete']")["data-autocomplete-url-value"]).to eq(groups_bugs_path)
      expect(edit.css("label.bug-chip input[type=checkbox][name='bug[affected_versions][]']")).not_to be_empty
      expect(edit.at_css("input[type=checkbox][name='bug[affected_versions][]'][value='17'][checked]")).to be_present
      expect(edit.at_css("textarea[name='bug[summary]']").text).to include("Edited summary text")
      expect(edit.at_css("textarea[name='bug[impact_note]']").text).to include("Edited impact note")
      expect(edit.css("textarea").map { |t| t["maxlength"] }).to eq([ Bugs::Values::TEXT_LIMIT.to_s ] * 2)
      expect(response.body).to include(">Agree<", ">Edit<")
    end

    it "opens thread links in the whole page" do
      other = create(:topic, title: "Public twin")
      published_run(other)
      create(:triage_link, pair: [ topic.id, other.id ].sort, evidence: "same_fix", source: "server")

      frame_get topic_triage_path(topic)

      link = Nokogiri::HTML(response.body).css("a").find { |a| a.text == "Public twin" }
      expect(link["target"]).to eq("_top")
    end

    it "shows the review status of a checked bug" do
      alice = create(:user, username: "alice")
      Bugs::Log.record!(topic_id: topic.id, kind: "agree", user: alice)

      frame_get topic_triage_path(topic)

      expect(response.body).to include("Checked by alice")
      expect(response.body).not_to include("not checked yet")
    end
  end

  describe "review panel" do
    let!(:run) { published_run }
    let!(:state) { create(:bug_state, topic: topic, triage_run: run, impact: "high", human: true) }

    it "shows values and endorsers to signed-in users on the current run" do
      other = create(:user, username: "carol")
      create(:wiki_edit, topic: topic, user: other, kind: "agree")
      state.update!(endorsement_count: 1)
      sign_in_as(member)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("carol")
      expect(response.body).to include("Agree")
      expect(response.body).to include("name=\"lock_version\"")
    end

    it "flags LLM differences with a take button" do
      state.update!(llm_differs: true)
      sign_in_as(member)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("Take LLM values")
    end

    it "marks earlier agreements" do
      state.update!(edited_at: 1.hour.ago)
      create(:wiki_edit, topic: topic, user: member, kind: "agree", created_at: 2.hours.ago)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("earlier version")
    end

    it "has no panel on an older run" do
      newer = published_run(age: -1)
      frame_get topic_triage_path(topic, run: run.id)
      expect(response.body).not_to include("bug-review-status")
      frame_get topic_triage_path(topic)
      expect(response.body).to include("bug-review-status")
      expect(newer).to be_present
    end

    it "marks links added since the review" do
      state.update!(reviewed_at: 2.days.ago)
      other = create(:topic, title: "Twin")
      published_run(other)
      TriageLink.upsert_pair!(topic.id, other.id, evidence: "same_fix", source: "agent")
      frame_get topic_triage_path(topic)
      expect(response.body).to include("added since review")
    end
  end
end
