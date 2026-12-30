# frozen_string_literal: true

require 'rails_helper'

RSpec.describe "Admin::ImapSyncStates", type: :request do
  def sign_in(email:, password: "secret")
    post session_path, params: { email: email, password: password }
    expect(response).to redirect_to(root_path)
  end

  def attach_verified_alias(user, email:)
    al = create(:alias, user: user, email: email)
    user.person.update!(default_alias_id: al.id) if user.person&.default_alias_id.nil?
    Alias.by_email(email).update_all(verified_at: Time.current)
    al
  end

  let!(:admin_user) { create(:user, password: "secret", password_confirmation: "secret", admin: true) }

  before do
    attach_verified_alias(admin_user, email: "admin@example.com")
    sign_in(email: "admin@example.com")
  end

  it 'renders JSON with metrics' do
    ImapSyncState.create!(mailbox_label: 'INBOX', last_uid: 42, last_fetched_count: 3, last_ingested_count: 2)
    get "/admin/imap_sync_states.json"
    expect(response).to have_http_status(:ok)
    json = JSON.parse(response.body)
    expect(json).to be_a(Array)
    expect(json.first).to include('mailbox_label' => 'INBOX', 'last_uid' => 42)
  end

  it 'shows the mode and the numbers of the list mail check' do
    ImapSyncState.create!(mailbox_label: 'INBOX', list_mail_mode: 'log', list_mail_log_since: Time.utc(2026, 1, 2),
                          list_mail_counts: { 'refused' => 17 }, refused_count: 3, refused_total: 45)
    get "/admin/imap_sync_states"
    expect(response.body).to include('2026-01-02 00:00:00', 'Would be refused: 17', '<td>3</td>', '<td>45</td>')
    get "/admin/imap_sync_states.json"
    expect(JSON.parse(response.body).first).to include('list_mail_mode' => 'log', 'refused_total' => 45)
  end

  it "shows failed mail separately from log misses" do
    state = ImapSyncState.for_label
    %w[missing missed].each_with_index do |reason, i|
      ImapAttempt.create!(imap_sync_state: state, receiver: "test", folder: "Junk", uidvalidity: 2,
        uid: i + 1, stage: "fetch", attempts: 1, reason: reason, failed_at: Time.current)
    end
    get "/admin/imap_sync_states"
    expect(response.body).to include("Failed mail (1)", "Missed in log mode (1)", "missing")
    state.destroy!
    expect(ImapAttempt.count).to eq(0)
  end

  it 'renders HTML table' do
    ImapSyncState.create!(mailbox_label: 'INBOX')
    get "/admin/imap_sync_states"
    expect(response).to have_http_status(:ok)
    expect(response.body).to include('IMAP Sync Status')
  end
end
