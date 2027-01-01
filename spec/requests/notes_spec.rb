require "rails_helper"

RSpec.describe "Notes", type: :request do
  def sign_in(email:, password: "secret")
    post session_path, params: { email: email, password: password }
    expect(response).to redirect_to(root_path)
  end

  def attach_verified_alias(user, email:, primary: true)
    al = create(:alias, user: user, email: email)
    if primary && user.person&.default_alias_id.nil?
      user.person.update!(default_alias_id: al.id)
    end
    Alias.by_email(email).update_all(verified_at: Time.current)
    al
  end

  let!(:topic) { create(:topic) }
  let!(:author) { create(:user, password: "secret", password_confirmation: "secret") }
  let!(:note) { Note.create!(topic: topic, author: author, body: "Original note") }
  let!(:other_user) { create(:user, password: "secret", password_confirmation: "secret") }

  before do
    attach_verified_alias(other_user, email: "other@example.com")
    sign_in(email: "other@example.com")
  end

  describe "POST /notes on a page opened before a merge" do
    let(:target) { create(:topic) }
    let!(:message) { create(:message, topic: topic) }

    before do
      TopicMergeService.new(source_topic: topic, target_topic: target, merged_by: nil, automatic: true).call
    end

    it "puts a thread note on the merged-into thread" do
      post notes_path, params: { note: { topic_id: topic.id, body: "thread note" } }

      expect(Note.find_by!(body: "thread note").topic_id).to eq(target.id)
      expect(response).to redirect_to(%r{\A#{Regexp.escape(topic_url(target))}})
    end

    it "finds a message that moved with the merge" do
      post notes_path, params: { note: { topic_id: topic.id, message_id: message.id, body: "message note" } }

      expect(Note.find_by!(body: "message note")).to have_attributes(topic_id: target.id, message_id: message.id)
    end
  end

  %i[patch delete].each do |method|
    describe "#{method.upcase} /notes/:id" do
      subject(:change_note) do
        process method, note_path(note), params: { note: { body: "Changed note" } }
      end

      it "responds like a missing note for private and deleted notes", :aggregate_failures do
        deleted_note = create(:note, topic:, author:, deleted_at: Time.current)
        deleted_global_note = create(:note, topic:, author:, global: true, deleted_at: Time.current)
        process method, note_path(Note.maximum(:id) + 1)
        expect(response).to have_http_status(:not_found)
        not_found_body = response.body

        [ note, deleted_note, deleted_global_note ].each do |hidden_note|
          expect {
            process method, note_path(hidden_note), params: { note: { body: "Changed note" } }
          }.not_to change { hidden_note.reload.attributes }

          expect(response).to have_http_status(:not_found)
          expect(response.body).to eq(not_found_body)
          expect(response.location).to be_nil
          expect(flash[:alert]).to be_nil
        end
      end

      it "returns not found to admins for private notes" do
        sign_in_as(create(:user, admin: true))

        expect { change_note }.not_to change { note.reload.attributes }
        expect(response).to have_http_status(:not_found)
      end

      shared_examples "a visible note owned by someone else" do
        it "keeps the edit permission alert" do
          expect { change_note }.not_to change { note.reload.attributes }
          expect(response).to redirect_to(topic_path(topic))
          expect(flash[:alert]).to eq("You can edit or delete your own notes")
        end
      end

      context "with a user mention" do
        before { create(:note_mention, note:, mentionable: other_user) }

        it_behaves_like "a visible note owned by someone else"
      end

      context "with a team mention" do
        before do
          membership = create(:team_member, user: other_user)
          create(:note_mention, note:, mentionable: membership.team)
        end

        it_behaves_like "a visible note owned by someone else"
      end

      context "with a global note" do
        before { note.update!(global: true) }

        it_behaves_like "a visible note owned by someone else"
      end

      it "tells the author the note has been deleted" do
        sign_in_as(author)
        note.update!(deleted_at: Time.current)

        expect { change_note }.not_to change { note.reload.attributes }
        expect(response).to redirect_to(topic_path(topic))
        expect(flash[:alert]).to eq("Note has been deleted")
      end
    end
  end

  it "lets authors update their notes" do
    sign_in_as(author)
    patch note_path(note), params: { note: { body: "Changed note" } }

    expect(note.reload.body).to eq("Changed note")
    expect(flash[:notice]).to eq("Note updated")
  end

  it "lets authors delete their notes" do
    sign_in_as(author)
    delete note_path(note)

    expect(note.reload.deleted_at).to be_present
    expect(flash[:notice]).to eq("Note deleted")
  end

  describe "admin moderation" do
    let!(:admin) { create(:user, admin: true) }
    let!(:global_note) { Note.create!(topic: topic, author: author, body: "@global", global: true) }

    before { sign_in_as(admin) }

    it "lets admins delete global notes" do
      delete note_path(global_note)
      expect(global_note.reload.deleted_at).to be_present
    end

    it "lets admins update global notes" do
      tag = create(:global_tag)
      body = "@global ##{tag.name} Changed"
      patch note_path(global_note), params: { note: { body: } }

      expect(global_note.reload).to have_attributes(body:, global: true)
      expect(flash[:notice]).to eq("Note updated")
    end
  end
end
