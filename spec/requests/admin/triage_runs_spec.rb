require "rails_helper"

RSpec.describe "Admin::TriageRuns", type: :request do
  it "redirects non-admins" do
    sign_in_as(create(:user, admin: false))
    get admin_triage_runs_path
    expect(response).to redirect_to(root_path)
    post release_admin_triage_run_path(create(:triage_run))
    expect(response).to redirect_to(root_path)
  end

  describe "as admin" do
    let(:admin) { create(:user, admin: true) }

    before do
      Triage::Setup.call!
      sign_in_as(admin)
    end

    let!(:done) do
      create(:triage_run, topic: create(:topic, title: "Crash in foo"), model: "claude-opus", effort: "high", verdict: "confirmed_bug",
                          repro_status: "reproduced", input_tokens: 4321, duration_s: 12.0, result: { "summary" => "<b>boom</b>" })
    end
    let!(:dry) do
      create(:triage_run, topic: create(:topic, title: "Dry thread"), held: "dry", input_tokens: 10, verdict: "needs_info", result: { "summary" => "s" })
    end
    let!(:secure) do
      create(:triage_run, topic: create(:topic, title: "Secure thread"), held: "security")
    end
    let!(:failed) do
      create(:triage_run, topic: create(:topic, title: "Broken run"), status: "failed", failure_kind: "schema", error: "schema: bad")
    end

    it "lists every run with counts" do
      get admin_triage_runs_path(sort: "tokens")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Crash in foo", "Dry thread", "Secure thread", "Broken run", "4321", "schema")
      expect(response.body).to include("requeue:", "first:", "remaining", "failed: 1", "done: 3", "held dry: 1", "held security: 1")
      expect(response.body.index("Crash in foo")).to be < response.body.index("Dry thread")
    end

    it "filters by status, phase and held" do
      get admin_triage_runs_path(status: "failed")
      expect(response.body).to include("Broken run")
      expect(response.body).not_to include("Crash in foo")

      get admin_triage_runs_path(held: "dry")
      expect(response.body).to include("Dry thread")
      expect(response.body).not_to include("Secure thread")

      get admin_triage_runs_path(held: "security")
      expect(response.body).to include("Secure thread")
      expect(response.body).not_to include("Dry thread")

      get admin_triage_runs_path(held: "none", status: "done")
      expect(response.body).to include("Crash in foo")
      expect(response.body).not_to include("Dry thread", "Secure thread", "Broken run")

      create(:triage_run, topic: create(:topic, title: "Requeued one"), phase: "requeue")
      get admin_triage_runs_path(phase: "requeue")
      expect(response.body).to include("Requeued one")
      expect(response.body).not_to include("Crash in foo")
    end

    it "filters by failure kind and counts the kinds" do
      create(:triage_run, topic: create(:topic, title: "Refused one"), status: "failed", failure_kind: "refused")
      get admin_triage_runs_path(kind: "refused")
      expect(response.body).to include("Refused one", "kind refused: 1", "kind schema: 1")
      expect(response.body).not_to include("Broken run", "Crash in foo")
      expect(response.body).to include(admin_triage_runs_path(kind: "schema"))

      get admin_triage_runs_path(kind: "nope")
      expect(response.body).to include("Refused one", "Broken run", "Crash in foo")
    end

    it "ignores unknown filters and sorts" do
      get admin_triage_runs_path(status: "x", held: "y", sort: "z; drop")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Crash in foo", "Broken run")
    end

    it "does not load the results of the listed runs" do
      sql = captured_queries { get admin_triage_runs_path }.grep(/FROM "triage_runs"/)

      expect(response.body).to include("Crash in foo", "confirmed_bug reproduced")
      expect(sql).not_to be_empty
      expect(sql.grep(/"triage_runs"\.\*|"result"/)).to be_empty
    end

    it "sorts by duration" do
      get admin_triage_runs_path(sort: "duration")
      expect(response.body.index("Crash in foo")).to be < response.body.index("Dry thread")
    end

    it "shows a run with files, matrix, commits, links and escaped logs" do
      create(:triage_check, triage_run: done, version: "17", flavor: "debug", outcome: "fail")
      create(:triage_commit, triage_run: done, role: "fix", sha: "a" * 40, version: "master")
      other = create(:topic, title: "Same bug elsewhere")
      create(:triage_link, pair: [ done.topic_id, other.id ].sort, triage_run: done)
      test_file = create(:triage_file, triage_run: done, name: "test.patch")
      events = create(:triage_file, triage_run: done, name: "logs/agent-events.txt", kind: "log",
                                    body: "x" * 30_000 + "<script>alert(1)</script>")
      create(:triage_file, triage_run: done, name: "logs/agent-stderr.txt", kind: "log", body: "err <b>bad</b>")

      get admin_triage_run_path(done)
      expect(response).to have_http_status(:ok)
      body = response.body
      expect(body).to include("claude-opus / high", "FAIL", "a" * 40, "Same bug elsewhere", "judged")
      expect(body).to include(file_topic_triage_path(done.topic, test_file), file_topic_triage_path(done.topic, events))
      expect(body).to include("&lt;script&gt;alert(1)&lt;/script&gt;", "err &lt;b&gt;bad&lt;/b&gt;", "&lt;b&gt;boom&lt;/b&gt;")
      expect(body).not_to include("<script>alert(1)</script>", "<b>boom</b>")
      expect(body).not_to include("x" * 25_000)
      expect(body).to include("Re-queue thread")
      expect(body).not_to include("Release")
    end

    it "shows the error and renders a bare run" do
      get admin_triage_run_path(failed)
      expect(response.body).to include("schema: bad", "schema")
      expect(response.body).not_to include("Release")
    end

    it "shows the release button for a dry run only" do
      get admin_triage_run_path(dry)
      expect(response.body).to include("Release")
      get admin_triage_run_path(secure)
      expect(response.body).not_to include(release_admin_triage_run_path(secure))
    end

    it "404s an unknown run" do
      get admin_triage_run_path(0)
      expect(response).to have_http_status(:not_found)
    end

    describe "requeue" do
      it "creates a request for the thread" do
        expect { post requeue_admin_triage_run_path(done) }.to change { TriageRequest.where(topic_id: done.topic_id).count }.by(1)
        expect(TriageRequest.last.requested_by).to eq(admin)
        expect(flash[:notice]).to be_present
        expect(response).to redirect_to(admin_triage_run_path(done))
      end

      it "does not duplicate an open request" do
        post requeue_admin_triage_run_path(done)
        expect { post requeue_admin_triage_run_path(done) }.not_to change(TriageRequest, :count)
      end

      it "refuses a merged topic" do
        target = create(:topic)
        done.topic.update!(merged_into_topic_id: target.id)
        expect { post requeue_admin_triage_run_path(done) }.not_to change(TriageRequest, :count)
        expect(flash[:alert]).to be_present
      end
    end

    describe "release" do
      it "publishes a dry run" do
        post release_admin_triage_run_path(dry)
        expect(dry.reload.released_at).to be_present
        expect(dry.released_by).to eq(admin)
        expect(flash[:notice]).to be_present
      end

      it "refuses a done, a security-held and an already released run" do
        post release_admin_triage_run_path(done)
        expect(flash[:alert]).to be_present
        post release_admin_triage_run_path(secure)
        expect(secure.reload.released_at).to be_nil
        expect(flash[:alert]).to be_present
        post release_admin_triage_run_path(dry)
        post release_admin_triage_run_path(dry)
        expect(flash[:alert]).to include("already released")
      end

      it "refuses a dry run of a thread under a security hold" do
        create(:triage_hold, topic: dry.topic, reason: "security")
        post release_admin_triage_run_path(dry)
        expect(dry.reload.released_at).to be_nil
        expect(flash[:alert]).to be_present
      end
    end
  end
end
