require "rails_helper"

RSpec.describe "Admin::TriageRuns", type: :request do
  it "redirects non-admins" do
    sign_in_as(create(:user, admin: false))
    get admin_triage_runs_path
    expect(response).to redirect_to(root_path)
    post requeue_admin_triage_run_path(create(:triage_run))
    expect(response).to redirect_to(root_path)
    post queue_topic_admin_triage_runs_path(topic_id: create(:topic).id)
    expect(response).to redirect_to(root_path)
    expect(TriageRequest.count).to eq(0)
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
    let!(:secure) do
      create(:triage_run, topic: create(:topic, title: "Secure thread"), held: "security")
    end
    let!(:failed) do
      create(:triage_run, topic: create(:topic, title: "Broken run"), status: "failed", failure_kind: "schema", error: "schema: bad")
    end

    it "lists every run with counts" do
      get admin_triage_runs_path(sort: "tokens")
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Crash in foo", "Secure thread", "Broken run", "4321", "schema")
      expect(response.body).to include("requeue:", "first:", "remaining", "failed: 1", "done: 2", "held security: 1")
      expect(response.body.index("Crash in foo")).to be < response.body.index("Secure thread")
    end

    describe "threads that wait for an admin" do
      let!(:topic) do
        create(:topic, title: "Called a bug by hand").tap { |t| create(:classification_state, topic: t, kind: "bug") }
      end

      def row
        get admin_triage_runs_path
        Nokogiri::HTML(response.body).css("tr").find { |tr| tr.text.include?(topic.title) }&.text
      end

      def edited(by:, **diff)
        create(:wiki_edit, domain: "classification", kind: "edit", topic:, user: by, diff: diff.stringify_keys)
      end

      it "names the newest edit that made it a bug" do
        edited(by: create(:user, username: "first"), kind: [ nil, "bug" ])
        edited(by: create(:user, username: "second"), not_a_bug: [ true, false ])
        edited(by: create(:user, username: "third"), not_a_bug: [ false, true ])
        edited(by: create(:user, username: "fourth"), kind: [ "bug", "refactor" ], not_a_bug: [ true, false ])
        create(:wiki_edit, domain: "classification", kind: "agree", topic:, user: create(:user, username: "fifth"))
        text = row
        expect(text).to include("second, ")
        expect(text).not_to match(/first|third|fourth|fifth/)
        edited(by: create(:user, username: "seventh"), kind: [ nil, "bug" ], not_a_bug: [ false, true ])
        expect(row).to include("second, ")

        edited(by: create(:user, username: "sixth"), kind: [ "refactor", "bug" ], not_a_bug: [ false, false ])
        expect(row).to include("sixth, ")
      end

      it "says so if there is no such edit or no name" do
        expect(row).to include("no recorded edit")
        user = create(:user, username: nil)
        edited(by: user, kind: [ nil, "bug" ])
        expect(row).to include("someone, ")
      end

      it "queues a thread with the button" do
        post queue_topic_admin_triage_runs_path(topic_id: topic.id)
        expect(response).to redirect_to(admin_triage_runs_path)
        expect(TriageRequest.open.sole).to have_attributes(topic_id: topic.id, requested_by_id: admin.id)
        expect(row).to be_nil
      end

      it "refuses a merged thread" do
        topic.update!(merged_into_topic: create(:topic))
        post queue_topic_admin_triage_runs_path(topic_id: topic.id)
        expect(flash[:alert]).to be_present
        expect(TriageRequest.count).to eq(0)
      end

      it "has pages of its own" do
        older = create(:topic, title: "Older one", last_message_at: 1.year.ago)
        create(:classification_state, topic: older, kind: "bug")
        topic.update_columns(last_message_at: Time.current)
        stub_const("Admin::TriageRunsController::WAITING_PER_PAGE", 1)
        runs = TriageRun.count
        get admin_triage_runs_path
        expect(response.body).to include("Called a bug by hand", "waiting_page=2")
        expect(response.body).not_to include("Older one")

        get admin_triage_runs_path(waiting_page: 2)
        expect(response.body).to include("Older one")
        expect(response.body).not_to include("Called a bug by hand")
        expect(response.body.scan(%r{href="/admin/triage_runs/\d+"}).size).to eq(runs)

        post queue_topic_admin_triage_runs_path(topic_id: older.id, waiting_page: 2)
        expect(response).to redirect_to(admin_triage_runs_path(waiting_page: 2))
        follow_redirect!
        expect(response.body).to include("Called a bug by hand")
      end
    end

    it "filters by status, phase and held" do
      get admin_triage_runs_path(status: "failed")
      expect(response.body).to include("Broken run")
      expect(response.body).not_to include("Crash in foo")

      get admin_triage_runs_path(held: "security")
      expect(response.body).to include("Secure thread")
      expect(response.body).not_to include("Crash in foo")

      get admin_triage_runs_path(held: "none", status: "done")
      expect(response.body).to include("Crash in foo")
      expect(response.body).not_to include("Secure thread", "Broken run")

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
  end
end
