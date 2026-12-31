require "rails_helper"

RSpec.describe AccountDeletionService do
  let(:user) { create(:user, username: "leaver", password: "secret", password_confirmation: "secret") }
  let(:person) { user.person }
  let(:topic) { create(:topic) }

  before { allow(Net::HTTP).to receive(:post_form).and_return(double(code: "200", body: "")) }

  def call = described_class.new(user).call

  it "keeps a tombstone without credentials or username, but keeps the reservation" do
    call
    user.reload
    expect(user.deleted_at).to be_present
    expect(user.username).to be_nil
    expect(user.password_digest).to be_nil
    expect(user.person_id).to be_nil
    expect(NameReservation.find_by(name: "leaver")).to be_present
  end

  it "deletes aliases that never appeared in the archive, and their person" do
    al = create(:alias, user: user, person: person, email: "private@example.com", verified_at: Time.current)
    call
    expect(Alias.exists?(al.id)).to be false
    expect(Person.exists?(person.id)).to be false
  end

  it "detaches archive aliases and keeps the person" do
    private_al = create(:alias, user: user, person: person, email: "private@example.com", verified_at: Time.current)
    archive_al = create(:alias, user: user, person: person, email: "hacker@example.com", verified_at: Time.current)
    create(:message, sender_alias: archive_al, topic: topic)
    call
    expect(Alias.exists?(private_al.id)).to be false
    expect(archive_al.reload).to have_attributes(user_id: nil, verified_at: nil)
    expect(person.reload.default_alias_id).to eq(archive_al.id)
  end

  it "deletes private notes and keeps global ones" do
    private_note = create(:note, author: user, topic: topic)
    global_note = create(:note, author: user, topic: topic, global: true)
    call
    expect(Note.exists?(private_note.id)).to be false
    expect(global_note.reload.author_id).to eq(user.id)
    expect(ApplicationController.helpers.display_name_for_user(global_note.author)).to eq("Deleted user")
  end

  it "deletes personal state" do
    other = create(:user)
    other_note = create(:note, author: other, topic: topic)
    NoteMention.create!(note: other_note, mentionable: user)
    TopicStar.create!(user: user, topic: topic)
    TopicIgnore.create!(user: user, topic: topic)
    UserFeature.create!(user: user, feature: "email_sending")
    search = SavedSearch.create!(name: "mine", query: "foo", scope: "user", user: user)
    create(:identity, user: user, refresh_token: "r-tok")

    call

    expect(NoteMention.where(mentionable: user)).to be_empty
    expect(TopicStar.where(user_id: user.id)).to be_empty
    expect(TopicIgnore.where(user_id: user.id)).to be_empty
    expect(UserFeature.where(user_id: user.id)).to be_empty
    expect(SavedSearch.exists?(search.id)).to be false
    expect(Identity.where(user_id: user.id)).to be_empty
    expect(Net::HTTP).to have_received(:post_form).with(URI("https://oauth2.googleapis.com/revoke"), token: "r-tok")
  end

  it "deletes drafts, their attachments and tokens, and unlinks others' drafts from the tokens" do
    draft = create(:outgoing_draft, user: user)
    create(:draft_attachment, outgoing_draft: draft)
    token = ApiToken.issue!(user: user, name: "laptop").first
    other = create(:outgoing_draft, created_via_token: token, last_edited_via_token: token)
    create(:outgoing_draft, user: user, created_via_token: token, last_edited_via_token: token)

    call

    expect(OutgoingDraft.where(user_id: user.id)).to be_empty
    expect(DraftAttachment.where(outgoing_draft_id: draft.id)).to be_empty
    expect(ApiToken.where(user_id: user.id)).to be_empty
    expect(other.reload).to have_attributes(created_via_token_id: nil, last_edited_via_token_id: nil)
  end

  it "disables the mailbox, keeps its names and replaces the mail password hash" do
    user = create(:user, username: "dutow")
    mailbox = Mailbox.grant!(user: user, login: "dutow")
    mailbox.add_alias("zsolt.parragi")
    mailbox.change_password("a long mail password")
    old = mailbox.reload.password_hash
    described_class.new(user).call
    expect(mailbox.reload).to be_disabled
    expect(NameReservation.where(name: %w[dutow zsolt.parragi]).count).to eq(2)
    expect(mailbox.password_hash).not_to eq(old)
    expect(MailPasswordHash.matches?(mailbox.password_hash, "a long mail password")).to be(false)
    expect(mailbox.password_hash).to start_with(MailPasswordHash::PREFIX)
  end

  it "removes invitations to the user, and keeps sent ones without the sender" do
    received = create(:team_invitation, user: user)
    sent = create(:team_invitation, inviter: user)
    user.update_columns(team_invites_since: Time.current, team_invites_count: 3)

    call

    expect(TeamInvitation.exists?(received.id)).to be false
    expect(sent.reload.inviter_id).to be_nil
    expect(user.reload).to have_attributes(team_invites_since: nil, team_invites_count: 0)
  end

  it "nulls sent_via_identity_id on messages sent through the site and keeps the messages", :aggregate_failures do
    al = create(:alias, user: user, person: person, email: "sender@example.com", verified_at: Time.current)
    identity = create(:identity, user: user, refresh_token: "r-tok")
    sent_msg = create(:message, topic: topic, sender: al, sender_person_id: person.id,
                      state: Message::STATE_SENT, sent_at: 1.hour.ago,
                      sent_via_identity_id: identity.id, sent_to_address: "pgsql-hackers@lists.postgresql.org")
    pending_msg = create(:message, topic: topic, sender: al, sender_person_id: person.id,
                         state: Message::STATE_PENDING, sent_at: 5.minutes.ago,
                         sent_via_identity_id: identity.id, sent_to_address: "pgsql-hackers@lists.postgresql.org")

    other_user = create(:user)
    other_al = create(:alias, user: other_user, person: other_user.person, email: "other@example.com", verified_at: Time.current)
    other_identity = create(:identity, user: other_user)
    other_msg = create(:message, topic: topic, sender: other_al, sender_person_id: other_user.person.id,
                       state: Message::STATE_SENT, sent_via_identity_id: other_identity.id)

    call

    expect(user.reload.deleted_at).to be_present
    expect(Identity.where(user_id: user.id)).to be_empty
    expect(sent_msg.reload).to have_attributes(sent_via_identity_id: nil, state: Message::STATE_SENT)
    expect(pending_msg.reload).to have_attributes(sent_via_identity_id: nil, state: Message::STATE_PENDING)
    expect(al.reload).to have_attributes(user_id: nil, verified_at: nil)
    expect(Person.exists?(person.id)).to be true
    expect(other_msg.reload.sent_via_identity_id).to eq(other_identity.id)
    expect(Net::HTTP).to have_received(:post_form).with(URI("https://oauth2.googleapis.com/revoke"), token: "r-tok")
  end

  it "nullifies messages.sent_via_identity_id at the database level when an identity is deleted" do
    al = create(:alias, user: user, person: person, email: "fk@example.com", verified_at: Time.current)
    identity = create(:identity, user: user)
    msg = create(:message, topic: topic, sender: al, sender_person_id: person.id, sent_via_identity_id: identity.id)

    Identity.where(id: identity.id).delete_all

    expect(msg.reload.sent_via_identity_id).to be_nil
  end
end
