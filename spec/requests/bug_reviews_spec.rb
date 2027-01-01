require "rails_helper"

RSpec.describe "Bug review", type: :request do
  let(:user) { create(:user) }
  let(:topic) { create(:topic, title: "Crash in hash join") }
  let!(:run) { create(:triage_run, topic: topic, verdict: "confirmed_bug", impact: "low", result: { "verdict" => "confirmed_bug", "impact" => { "effect" => "error" }, "affected_versions" => [ "17" ] }) }
  let!(:state) { create(:bug_state, topic: topic, triage_run: run, impact: "low") }
  let(:stale_msg) { "Someone changed this bug since you loaded the page. Check the current version and try again." }

  def public_bug(title = "Other")
    t = create(:topic, title: title)
    r = create(:triage_run, topic: t, verdict: "confirmed_bug")
    create(:bug_state, topic: t, triage_run: r)
    t
  end

  describe "signed out" do
    it "redirects agree to sign in" do
      post agree_topic_bug_review_path(topic), params: { lock_version: state.lock_version }
      expect(response).to redirect_to(new_session_path)
      expect(WikiEdit.count).to eq(0)
    end

    it "shows no forms and no revert button" do
      create(:wiki_edit, topic: topic, kind: "edit", diff: { "impact" => [ "low", "high" ] })
      frame_get topic_triage_path(topic)
      expect(response.body).to include("changed impact low -&gt; high")
      expect(response.body).not_to include("Revert")
      expect(response.body).not_to include(">Agree<")
    end
  end

  describe "signed in" do
    before do
      sign_in_as(user)
      allow(Bugs::BotTags).to receive(:sync!)
    end

    it "agrees" do
      post agree_topic_bug_review_path(topic), params: { lock_version: state.lock_version }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:notice]).to eq("Agreed")
      expect(WikiEdit.where(topic: topic, kind: "agree", user: user)).to exist
    end

    it "404s for a held thread as non-admin" do
      create(:triage_hold, topic: topic, reason: "security")
      post agree_topic_bug_review_path(topic), params: { lock_version: state.lock_version }
      expect(response).to have_http_status(:not_found)
      expect(WikiEdit.count).to eq(0)
    end

    describe "a thread that was merged since the form was loaded" do
      let(:target) { public_bug("Target") }
      let(:merged_msg) { BugReviewsController::MERGED }

      before { topic.update!(merged_into_topic: target) }

      it "writes nothing to the other thread" do
        version = target.bug_state.lock_version
        patch topic_bug_review_path(topic), params: { lock_version: version, bug: { verdict: "confirmed_bug", impact: "high", effect: "error", affected_versions: [ "17" ] } }
        expect(response).to redirect_to(topic_triage_path(target))
        expect(flash[:alert]).to eq(merged_msg)
        post agree_topic_bug_review_path(topic), params: { lock_version: version }
        expect(flash[:alert]).to eq(merged_msg)
        expect(WikiEdit.count).to eq(0)
      end

      it "does not show where a held thread went" do
        create(:triage_hold, topic: target, reason: "security")
        post agree_topic_bug_review_path(topic), params: { lock_version: 0 }
        expect(response).to have_http_status(:not_found)
      end
    end

    it "refuses an edit if the merge happens after the thread was loaded" do
      target = public_bug("Target")
      allow(Bugs::Review).to receive(:new).and_wrap_original do |original, **args|
        Topic.where(id: topic.id).update_all(merged_into_topic_id: target.id)
        original.call(**args)
      end
      post agree_topic_bug_review_path(topic), params: { lock_version: state.lock_version }
      expect(response).to redirect_to(topic_triage_path(target))
      expect(flash[:alert]).to eq(BugReviewsController::MERGED)
      expect(WikiEdit.count).to eq(0)
    end

    it "links to the thread that the given one was merged into" do
      target = public_bug("Target")
      merged = create(:topic, merged_into_topic: target)
      post link_topic_bug_review_path(topic), params: { lock_version: state.lock_version, other_topic_id: merged.id }
      expect(flash[:notice]).to eq("Linked")
      expect(TriageLink.sole.attributes.values_at("topic_id", "other_topic_id")).to contain_exactly(topic.id, target.id)
    end

    it "refuses edits over the limit, but never half of one" do
      stub_const("Wiki::Limits::EDITS", 2)
      create(:wiki_edit, topic:, user:, kind: "agree")
      group = create(:feature_group, area: true, parent: create(:feature_group, category: true))
      create(:classification_state, topic:, kind: "bug")
      save = lambda do |impact|
        patch topic_bug_review_path(topic), params: {
          lock_version: state.reload.lock_version, feature_group: group.id, feature_group_name: group.name,
          bug: { verdict: "confirmed_bug", impact:, effect: "error", affected_versions: [ "17" ] }
        }
      end
      save.call("high")
      expect(flash[:notice]).to eq("Saved")
      expect(WikiEdit.where(user:).count).to be > 2
      expect { save.call("medium") }.not_to change(WikiEdit, :count)
      expect(flash[:alert]).to include("limit of 2 changes")
      expect(state.reload.impact).to eq("high")
      user.update!(admin: true)
      save.call("medium")
      expect(state.reload.impact).to eq("medium")
    end

    it "edits and shows the change in history" do
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version, bug: { verdict: "confirmed_bug", impact: "high", effect: "error", affected_versions: [ "17" ] } }
      expect(flash[:notice]).to eq("Saved")
      expect(state.reload.impact).to eq("high")
      frame_get topic_triage_path(topic)
      expect(response.body).to include("changed impact low -&gt; high")
      expect(response.body).to include("Revert")
    end

    it "refuses a stale lock_version" do
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version - 1, bug: { verdict: "needs_info" } }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:alert]).to eq(stale_msg)
      expect(state.reload.verdict).to eq("confirmed_bug")
    end

    it "links by thread url and unlinks" do
      other = public_bug
      post link_topic_bug_review_path(topic), params: { lock_version: state.lock_version, other_topic_id: "https://x/topics/#{other.id}" }
      expect(flash[:notice]).to eq("Linked")
      expect(TriageLink.for_topic(topic.id).count).to eq(1)
      frame_get topic_triage_path(topic)
      expect(response.body).to include("same bug", "by #{user.username}")
      post unlink_topic_bug_review_path(topic), params: { lock_version: state.reload.lock_version, other_topic_id: other.id }
      expect(flash[:notice]).to eq("Unlinked")
    end

    it "treats a missing lock_version as stale" do
      post agree_topic_bug_review_path(topic)
      expect(flash[:alert]).to eq(stale_msg)
      expect(WikiEdit.count).to eq(0)
    end

    it "links by pasted url without picking" do
      other = public_bug
      post link_topic_bug_review_path(topic), params: { lock_version: state.lock_version, other_topic_id: "", other_topic_query: "https://example.org/topics/#{other.id}", relation: "fix_together" }
      expect(flash[:notice]).to eq("Linked")
      expect(TriageLink.sole.relation).to eq("fix_together")
    end

    it "prefers the picked id over the typed text" do
      other = public_bug
      post link_topic_bug_review_path(topic), params: { lock_version: state.lock_version, other_topic_id: other.id, other_topic_query: "whatever title" }
      expect(flash[:notice]).to eq("Linked")
    end

    it "links as fix together and changes the kind" do
      other = public_bug
      post link_topic_bug_review_path(topic), params: { lock_version: state.lock_version, other_topic_id: other.id, relation: "fix_together" }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:notice]).to eq("Linked")
      expect(TriageLink.sole.relation).to eq("fix_together")
      post relink_topic_bug_review_path(topic), params: { lock_version: state.reload.lock_version, other_topic_id: other.id, relation: "same_bug" }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:notice]).to eq("Link changed")
      expect(TriageLink.sole.relation).to eq("same_bug")
      post relink_topic_bug_review_path(topic), params: { lock_version: state.reload.lock_version, other_topic_id: other.id, relation: "same_bug" }
      expect(flash[:alert]).to be_present
    end

    it "dismisses a suggestion" do
      other = public_bug
      run.update!(result: run.result.merge("related" => [ { "topic_id" => other.id, "relation" => "same_area", "evidence" => "e" } ]))
      post dismiss_topic_bug_review_path(topic), params: { lock_version: state.lock_version, other_topic_id: other.id }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:notice]).to eq("Suggestion dismissed")
      expect(TriageDismissal.sole.dismissed_by).to eq(user)
      post dismiss_topic_bug_review_path(topic), params: { lock_version: state.reload.lock_version, other_topic_id: other.id }
      expect(flash[:alert]).to be_present
      post dismiss_topic_bug_review_path(topic), params: { lock_version: state.lock_version - 1, other_topic_id: other.id }
      expect(flash[:alert]).to eq(stale_msg)
    end

    it "reverts an edit" do
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version, bug: { verdict: "confirmed_bug", impact: "high", effect: "error", affected_versions: [ "17" ] } }
      edit = WikiEdit.find_by(kind: "edit")
      post revert_topic_bug_review_path(topic), params: { lock_version: state.reload.lock_version, edit_id: edit.id }
      expect(flash[:notice]).to eq("Reverted")
      expect(state.reload.impact).to eq("low")
    end

    it "changes the group" do
      group = create(:feature_group, name: "Planner")
      post group_topic_bug_review_path(topic), params: { lock_version: state.lock_version, feature_group: group.slug }
      expect(flash[:notice]).to eq("Group changed")
      expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(group.id)
    end

    describe "group by typed name" do
      let!(:group) { create(:feature_group, name: "Logical replication") }

      def save(extra)
        patch topic_bug_review_path(topic), params: { lock_version: state.reload.lock_version, bug: { verdict: "confirmed_bug", impact: "low", effect: "error", affected_versions: [ "17" ] } }.merge(extra)
      end

      it "moves the thread to an exact name in any case" do
        save(feature_group: "", feature_group_name: "logical REPLICATION")
        expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(group.id)
      end

      it "refuses an unknown name" do
        save(feature_group: "", feature_group_name: "Nope")
        expect(flash[:alert]).to eq("Unknown feature group")
        expect(FeatureGroupTopic.find_by(topic_id: topic.id)).to be_nil
      end

      it "clears the group on a blank name" do
        FeatureGroupTopic.create!(topic:, feature_group: group, source: "human")
        save(feature_group: "", feature_group_name: " ")
        expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to be_nil
      end

      it "prefers the picked id" do
        save(feature_group: group.id.to_s, feature_group_name: "whatever")
        expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(group.id)
      end
    end

    it "takes LLM values" do
      state.update!(llm_differs: true)
      post take_llm_topic_bug_review_path(topic), params: { lock_version: state.reload.lock_version }
      expect(flash[:notice]).to eq("LLM values taken")
    end
  end

  describe "in the dialog" do
    let(:frame) { { "Turbo-Frame" => "topic-triage-modal" } }

    before do
      sign_in_as(user)
      allow(Bugs::BotTags).to receive(:sync!)
    end

    it "invalid submit renders alert in frame" do
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version, bug: { verdict: "confirmed_bug", impact: "", effect: "crash" } }, headers: frame
      expect(response).to have_http_status(:unprocessable_entity)
      html = Nokogiri::HTML(response.body)
      expect(html.at_css("turbo-frame#topic-triage-modal .flash.alert").text).to include("A confirmed bug needs an impact")
    end

    it "keeps the submitted edit open on an unknown group" do
      create(:bug_state, affected_versions: [ "16" ])
      patch topic_bug_review_path(topic), headers: frame,
            params: { lock_version: state.lock_version, feature_group: "", feature_group_name: "Nope",
                      bug: { verdict: "needs_info", impact: "high", effect: "crash", affected_versions: [ "16", "99<b>" ],
                             summary: "My long summary", impact_note: "My note" } }
      expect(response).to have_http_status(:unprocessable_entity)
      html = Nokogiri::HTML(response.body)
      expect(html.at_css("turbo-frame#topic-triage-modal .flash.alert").text).to include("Unknown feature group")
      form = html.at_css("details.triage-edit[open] form.bug-form")
      expect(form).to be_present
      expect(form.at_css("#bug_verdict option[selected]")["value"]).to eq("needs_info")
      expect(form.at_css("#bug_impact option[selected]")["value"]).to eq("high")
      expect(form.at_css("#bug_effect option[selected]")["value"]).to eq("crash")
      expect(form.at_css("#feature_group_name")["value"]).to eq("Nope")
      expect(form.css("input[name='bug[affected_versions][]'][checked]").map { |i| i["value"] }).to eq([ "16" ])
      expect(form.css("input[name='bug[affected_versions][]']").map { |i| i["value"] }).not_to include("99<b>")
      expect(form.at_css("#bug_summary").text.strip).to eq("My long summary")
      expect(form.at_css("#bug_impact_note").text.strip).to eq("My note")
      expect(form.at_css("input[name=lock_version]")["value"]).to eq(state.reload.lock_version.to_s)
      expect(state).to have_attributes(verdict: "confirmed_bug", impact: "low", summary: nil)
      expect(WikiEdit).not_to exist
      expect(FeatureGroupTopic.find_by(topic_id: topic.id)).to be_nil
    end

    it "keeps the submitted text on a stale save with the current lock_version" do
      state.update!(impact: "medium")
      patch topic_bug_review_path(topic), headers: frame,
            params: { lock_version: state.lock_version - 1,
                      bug: { verdict: "confirmed_bug", impact: "high", effect: "error", affected_versions: [ "17" ], summary: "Lost text" } }
      expect(response).to have_http_status(:unprocessable_entity)
      html = Nokogiri::HTML(response.body)
      expect(html.at_css(".flash.alert").text).to include("Someone changed this bug")
      form = html.at_css("details.triage-edit[open] form.bug-form")
      expect(form.at_css("#bug_summary").text.strip).to eq("Lost text")
      expect(form.at_css("input[name=lock_version]")["value"]).to eq(state.reload.lock_version.to_s)
      expect(state.impact).to eq("medium")
    end

    it "redirects after a good save in the frame" do
      patch topic_bug_review_path(topic), headers: frame,
            params: { lock_version: state.lock_version, bug: { verdict: "confirmed_bug", impact: "high", effect: "error", affected_versions: [ "17" ] } }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:notice]).to eq("Saved")
    end

    it "renders the notice and You agreed instead of Agree after agreeing", :aggregate_failures do
      post agree_topic_bug_review_path(topic), params: { lock_version: state.lock_version }, headers: frame
      follow_redirect!(headers: frame)
      html = Nokogiri::HTML(response.body)
      expect(html.at_css("turbo-frame#topic-triage-modal .flash.notice").text).to include("Agreed")
      expect(html.at_css(".bug-review-status").text).to include("Checked by #{user.username}")
      agreed = html.at_css("span.bug-agreed")
      expect(agreed.text).to eq("You agreed")
      expect(agreed["class"].split).to include("button", "button-secondary", "button-small")
      expect(agreed["aria-disabled"]).to eq("true")
      expect(html.css("form.triage-agree")).to be_empty
      expect(html.at_css("details.triage-edit")).to be_present
    end

    it "saves the summary, impact note and group in one edit" do
      group = create(:feature_group, name: "Planner")
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version, feature_group: group.id.to_s,
                                                    bug: { verdict: "confirmed_bug", impact: "low", effect: "error", affected_versions: [ "17" ],
                                                           summary: "New summary", impact_note: "New note" } }
      expect(flash[:alert]).to be_nil
      expect(flash[:notice]).to eq("Saved")
      expect(state.reload.summary).to eq("New summary")
      expect(state.impact_note).to eq("New note")
      expect(FeatureGroupTopic.find_by(topic_id: topic.id).feature_group_id).to eq(group.id)
    end

    it "logs the group row and endorses the bug when only the group changes" do
      cls = create(:classification_state, topic: topic, kind: "bug")
      group = create(:feature_group, name: "Planner")
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version, feature_group: group.id.to_s,
                                                    bug: { verdict: "confirmed_bug", impact: "low", effect: "error", affected_versions: [ "17" ] } }
      expect(flash[:notice]).to eq("Saved")
      expect(WikiEdit.where(kind: "group").pluck(:domain)).to eq([ "classification" ])
      expect(WikiEdit.pluck(:domain, :kind)).to contain_exactly(%w[classification group], %w[bug agree])
      expect(state.reload).to have_attributes(human: true, endorsement_count: 1)
      expect(cls.reload).to have_attributes(human: true, endorsement_count: 1)
    end

    it "refuses a stale group-only save" do
      group = create(:feature_group, name: "Planner")
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version - 1, feature_group: group.id.to_s,
                                                    bug: { verdict: "confirmed_bug", impact: "low", effect: "error", affected_versions: [ "17" ] } }
      expect(flash[:alert]).to eq(stale_msg)
      expect(WikiEdit).not_to exist
    end

    it "keeps the group when it is not changed" do
      group = create(:feature_group, name: "Planner")
      FeatureGroupTopic.create!(topic:, feature_group: group, source: "llm")
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version, feature_group: group.id.to_s,
                                                    bug: { verdict: "confirmed_bug", impact: "high", effect: "error", affected_versions: [ "17" ] } }
      expect(flash[:notice]).to eq("Saved")
      expect(WikiEdit.where(kind: "group")).not_to exist
    end

    it "offers suggestions with explicit relations and the raw LLM word as a label" do
      other = public_bug("Suggested twin")
      run.update!(result: run.result.merge("related" => [ { "topic_id" => other.id, "relation" => "same_area", "evidence" => "e" } ]))
      frame_get topic_triage_path(topic)
      html = Nokogiri::HTML(response.body)
      sugg = html.at_css(".triage-suggestions")
      expect(sugg.text).to include("Suggested twin", "same area")
      relations = sugg.css("form").filter_map { |f| f.at_css("input[name=relation]")&.[]("value") }
      expect(relations).to eq(%w[same_bug fix_together])
      expect(sugg.css("form").map { |f| f["action"] }).to include(dismiss_topic_bug_review_path(topic))
    end
  end

  describe "history" do
    it "ends with the LLM triage" do
      create(:wiki_edit, topic: topic, kind: "edit", diff: { "impact" => [ "low", "high" ] })
      frame_get topic_triage_path(topic)
      body = response.body
      expect(body).to include("LLM triage, run ##{run.id}")
      expect(body.index("changed impact low -&gt; high")).to be < body.index("LLM triage, run")
    end

    it "lists each classification row once" do
      create(:wiki_edit, domain: "classification", topic: topic, kind: "group_release", diff: {})
      frame_get topic_triage_path(topic)
      expect(response.body.scan("group released to the bot").size).to eq(1)
    end
  end

  describe "a held linked thread" do
    let(:held) { public_bug("Secret twin").tap { |t| create(:triage_hold, topic: t, reason: "security") } }
    let!(:llm_link) { create(:wiki_edit, topic: topic, user: nil, kind: "llm_link", diff: { "other_topic_id" => held.id, "evidence" => "same_fix" }) }
    let!(:added) { create(:wiki_edit, topic: topic, kind: "link_add", diff: { "other_topic_id" => held.id, "evidence" => "human" }) }

    def expect_no_held_rows
      frame_get topic_triage_path(topic)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("LLM linked", "hidden thread", "Secret twin", "Revert")
    end

    it "is not in the history for anonymous readers or members" do
      expect_no_held_rows
      sign_in_as(user)
      expect_no_held_rows
    end

    it "is in the history for admins" do
      sign_in_as(create(:user, admin: true))
      frame_get topic_triage_path(topic)
      expect(response.body).to include("LLM linked ##{held.id} Secret twin", "Revert")
    end

    it "refuses a member revert without naming the held thread" do
      sign_in_as(user)
      post revert_topic_bug_review_path(topic), params: { lock_version: state.lock_version, edit_id: added.id }
      expect(response).to redirect_to(topic_triage_path(topic))
      expect(flash[:alert]).to eq("No such change")
      expect(WikiEdit.count).to eq(2)
    end

    it "gives non-admins no review panel on the held thread" do
      frame_get topic_triage_path(held)
      expect(response.body).not_to include("bug-review-status", "LLM triage, run")
      sign_in_as(user)
      frame_get topic_triage_path(held)
      expect(response.body).not_to include("bug-review-status", "LLM triage, run")
      sign_in_as(create(:user, admin: true))
      frame_get topic_triage_path(held)
      expect(response.body).to include("bug-review-status", "LLM triage, run")
    end
  end

  describe "bot tags" do
    before { sign_in_as(user) }

    it "syncs the bot note on a verdict edit" do
      Triage::Setup.call!
      patch topic_bug_review_path(topic), params: { lock_version: state.lock_version, bug: { verdict: "needs_info", affected_versions: [ "17" ] } }
      expect(flash[:notice]).to eq("Saved")
      expect(state.reload.verdict).to eq("needs_info")
      expect(Note.where(topic: topic, author: Triage.bot_user)).to exist
    end
  end
end
