require "rails_helper"

RSpec.describe "Admin::TriageHolds", type: :request do
  let(:topic) { create(:topic, title: "Overflow in foo") }

  def held_run(t = topic, **attrs)
    security = { "is_security" => true, "attacker" => "a", "lacks" => "l", "gains" => "g", "reason" => "Lets a <b>user</b> read files" }
    create(:triage_run, { topic: t, held: "security", verdict: "confirmed_bug", repro_status: "reproduced", impact: "high",
                          result: triage_result("security" => security) }.merge(attrs))
  end

  it "redirects anonymous users and members and decides nothing" do
    hold = create(:triage_hold, topic:, reason: "security", triage_run: held_run)

    [ nil, create(:user) ].each do |user|
      sign_in_as(user) if user
      get admin_triage_holds_path
      expect(response).to redirect_to(root_path)
      post release_admin_triage_hold_path(topic)
      expect(response).to redirect_to(root_path)
      post clear_admin_triage_hold_path(topic)
      expect(response).to redirect_to(root_path)
    end
    expect(hold.reload.decided_at).to be_nil
  end

  describe "as admin" do
    let(:admin) { create(:user, admin: true, username: "boss") }

    before do
      Triage::Setup.call!
      sign_in_as(admin)
    end

    it "lists the active holds with their runs and the unreleased dry runs" do
      run = held_run
      create(:triage_hold, topic:, reason: "security", triage_run: run, created_at: Time.zone.parse("2026-11-30 10:00"))
      runless = create(:topic, title: "Hold without a run")
      create(:triage_hold, topic: runless, reason: "security")
      create(:triage_hold, topic: create(:topic, title: "Decided thread"), reason: "security", decision: "cleared", decided_at: 1.day.ago)
      2.times { create(:triage_run, held: "dry") }
      create(:triage_run, held: "dry", released_at: Time.current)
      create(:triage_run, topic:, held: "dry", created_at: 3.days.ago)

      get admin_triage_holds_path

      expect(response).to have_http_status(:ok)
      body = response.body
      expect(body).to include("Overflow in foo", "Hold without a run", "security", "2026-11-30")
      expect(body).to include(topic_triage_path(topic), admin_triage_run_path(run), "run #{run.id}")
      expect(body).to include(release_admin_triage_hold_path(topic), clear_admin_triage_hold_path(topic), release_admin_triage_hold_path(runless))
      expect(body).to include("Lets a &lt;b&gt;user&lt;/b&gt; read files")
      expect(body).not_to include("Lets a <b>user</b>")
      expect(body).not_to include("Decided thread")
      expect(body).to include("2 unreleased dry runs", "bin/rails triage:release_dry ADMIN=boss")
      expect(body).not_to include("release_all", "Release all", "Release publishes")
      expect(confirm(release_admin_triage_hold_path(topic))).to eq("End the hold and publish run #{run.id}?")
      expect(confirm(clear_admin_triage_hold_path(topic))).to eq("Not a security issue: end the hold and publish run #{run.id}?")
    end

    def confirm(action)
      Nokogiri::HTML(response.body).at_css(%(form[action="#{action}"]))["data-turbo-confirm"]
    end

    it "names the later held run that Release publishes" do
      first = held_run(created_at: 2.days.ago)
      create(:triage_hold, topic:, reason: "security", triage_run: first)
      later_security = { "is_security" => true, "attacker" => "a", "lacks" => "l", "gains" => "g", "reason" => "Writes <i>anywhere</i>" }
      later = held_run(verdict: "needs_info", impact: nil, result: triage_result("security" => later_security))
      create(:triage_run, topic:, status: "failed")

      get admin_triage_holds_path

      body = response.body
      expect(body).to include("run #{first.id}", "Release publishes", admin_triage_run_path(later), "run #{later.id}")
      expect(body).to include("reproduced - needs-info", "Writes &lt;i&gt;anywhere&lt;/i&gt;")
      expect(confirm(release_admin_triage_hold_path(topic))).to eq("End the hold and publish run #{later.id}?")

      post release_admin_triage_hold_path(topic)

      expect(TriageRun.public_current(topic.id)).to eq(later)
      expect(first.reload.released_at).to be_nil
    end

    it "says when Release has no run to publish" do
      create(:triage_hold, topic:, reason: "security")

      get admin_triage_holds_path

      expect(confirm(release_admin_triage_hold_path(topic))).to eq("End the hold? The thread has no done run to publish.")
      expect(response.body).not_to include("Release publishes")
    end

    it "says when there is nothing to decide" do
      get admin_triage_holds_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("No active holds", "0 unreleased dry runs")
    end

    describe "release" do
      it "publishes the current triage and ends the hold" do
        run = held_run
        hold = create(:triage_hold, topic:, reason: "security", triage_run: run)

        post release_admin_triage_hold_path(topic)

        expect(response).to redirect_to(admin_triage_holds_path)
        expect(flash[:notice]).to be_present
        expect(hold.reload).to have_attributes(decision: "released", decided_by_id: admin.id)
        expect(run.reload).to have_attributes(released_by_id: admin.id)
        expect(TriageRun.public_current(topic.id)).to eq(run)
        expect(Triage::Holds.cleared?(topic.id)).to be(false)
      end

      it "alerts when the thread has no active hold" do
        post release_admin_triage_hold_path(topic)

        expect(response).to redirect_to(admin_triage_holds_path)
        expect(flash[:alert]).to include("no active hold")
      end

      it "answers 404 for an unknown topic" do
        post release_admin_triage_hold_path(0)
        expect(response).to have_http_status(:not_found)
      end
    end

    describe "clear" do
      it "ends the hold as not a security issue and releases the held runs" do
        older = held_run(created_at: 2.days.ago)
        run = held_run
        hold = create(:triage_hold, topic:, reason: "security", triage_run: older)

        post clear_admin_triage_hold_path(topic)

        expect(response).to redirect_to(admin_triage_holds_path)
        expect(flash[:notice]).to be_present
        expect(hold.reload).to have_attributes(decision: "cleared", decided_by_id: admin.id)
        expect([ older, run ].map { |r| r.reload.released_by_id }).to eq([ admin.id, admin.id ])
        expect(Triage::Holds.cleared?(topic.id)).to be(true)
      end

      it "alerts when the hold was already decided" do
        create(:triage_hold, topic:, reason: "security", decision: "released", decided_at: 1.hour.ago)

        post clear_admin_triage_hold_path(topic)

        expect(flash[:alert]).to include("no active hold")
        expect(Triage::Holds.cleared?(topic.id)).to be(false)
      end
    end
  end
end
