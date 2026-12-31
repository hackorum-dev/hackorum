require "rails_helper"

RSpec.describe "Mails about changes of the access", type: :request do
  include ActiveJob::TestHelper

  let(:user) { create(:user, username: "owner", password: "oldsecret", password_confirmation: "oldsecret") }
  let!(:address) { create(:alias, user: user, person: user.person, name: "Owner", email: "Me@example.com", verified_at: 3.days.ago) }
  let!(:work) { create(:alias, user: user, person: user.person, name: "Owner", email: "work@example.com", verified_at: 1.day.ago) }
  let(:reviewer) { create(:agentic_reviewer, user: user, name: "reviewbot") }
  let!(:identity) { create(:identity, user: user, uid: "mine", email: "me@example.com") }
  let(:mails) { AccessMail.order(:id) }

  before do
    allow(OAuth::GoogleHttp).to receive(:post_form)
    %w[agentic_reviews email_sending].each { |feature| create(:user_feature, user: user, feature: feature) }
    Mailbox.grant!(user: user, login: "owner")
    sign_in
  end

  def sign_in(password: "oldsecret")
    post session_path, params: { email: "me@example.com", password: password }
    expect(response).to redirect_to(root_path)
  end

  def google(mode, uid: "new", email: "new@example.com")
    mock_google_oauth(uid: uid, email: email, credentials: { token: "a", refresh_token: "r", scope: OAuth::Scopes::SEND })
    post "/auth/google_oauth2?#{mode}"
    follow_redirect!
  end

  def verify(email, name: "New")
    _, raw = UserToken.issue!(purpose: "add_alias", user: user, email: email, metadata: { name: name }.to_json)
    post verification_path, params: { token: raw }
    raw
  end

  def change_password(password = "newsecret")
    patch settings_update_current_password_path, params: { password: password, password_confirmation: password }
  end

  {
    "a changed password" => [ -> { change_password }, "password changed", [ "The password was changed" ] ],
    "a reset" => [ lambda {
      ApiToken.issue!(user: user, name: "laptop")
      ApiToken.issue!(user: user, name: "ended").first.revoke!
      _, raw = UserToken.issue!(purpose: "reset_password", user: user, email: "work@example.com")
      patch password_path, params: { token: raw, password: "newsecret", password_confirmation: "newsecret" }
    }, "password reset", [ "sent to work@example.com", "active tokens: laptop\n", "Google logins: me@example.com", "addresses: me@example.com, work@example.com" ] ],
    "an added address" => [ -> { verify("new@example.com") }, "address added", [ "new@example.com was added" ] ],
    "a removed address" => [ -> { delete address_settings_email_path(work) }, "address removed", [ "work@example.com was removed", "write to the administrator" ] ],
    "the removed primary address" => [ -> { delete address_settings_email_path(address) }, "address removed", [ "me@example.com was removed", "work@example.com now", "/help/privacy" ] ],
    "another primary address" => [ -> { post primary_settings_email_path(work) }, "primary address changed", [ "from Me@example.com to work@example.com", "write to the administrator" ] ],
    "a connected login with a new address" => [ -> { google("link=1") }, "Google login connected", [ "login new@example.com was connected", "address new@example.com was added" ] ],
    "a disconnected login" => [ -> { delete settings_identity_path(identity) }, "Google login disconnected", [ "me@example.com was disconnected" ] ],
    "sending with a connected login" => [ -> { google("send=1", uid: "mine", email: "me@example.com") }, "sending with Google authorized", [ "login me@example.com" ] ],
    "sending with a new login" => [ -> { google("send=1") }, "sending with Google authorized", [ "login new@example.com was connected", "address new@example.com was added" ] ],
    "an API token" => [ -> { post settings_api_tokens_path, params: { name: "laptop" } }, "token created", [ 'API token "laptop"' ] ],
    "a reviewer token" => [ -> { post settings_agentic_reviewer_tokens_path(reviewer), params: { name: "ci" } }, "token created", [ '"ci" of the agentic reviewer "reviewbot"' ] ],
    "the mailbox password" => [ -> { patch settings_mailbox_path, params: { password: "mail secret one", password_confirmation: "mail secret one" } }, "mailbox password changed", [ "mailbox was changed" ] ],
    "a generated mailbox password" => [ -> { post generate_settings_mailbox_path }, "mailbox password changed", [ "mailbox was changed" ] ],
    "the deleted account" => [ -> { post settings_deletion_path, params: { confirmation: "DELETE" } }, "account deleted", [ "account was deleted", "write to the administrator" ] ]
  }.each do |name, (request, subject, texts)|
    it "sends one about #{name} to the primary address from before", :aggregate_failures do
      instance_exec(&request)

      expect(mails.map { |mail| [ mail.recipient, mail.subject ] }).to eq([ [ "me@example.com", "Your Hackorum account: #{subject}" ] ])
      expect(mails.first.body).to include("owner", "UTC", *texts)
      expect(mails.first.body).not_to match(/token=|hko_/)
      expect(mails.first.body).to include("change the password", "/settings/account") unless subject == "account deleted"
    end
  end

  it "tells a first password from a changed one" do
    user.update_columns(password_digest: nil)
    google("", uid: "mine", email: "me@example.com")
    change_password
    expect(mails.map(&:subject)).to eq([ "Your Hackorum account: password set" ])
  end

  it "sends none without a change of the access", :aggregate_failures do
    second = create(:alias, user: user, person: user.person, name: "Second", email: "me@example.com", verified_at: 1.day.ago)
    third = create(:alias, user: user, person: user.person, name: "Third", email: "me@example.com", verified_at: 1.day.ago)
    token, = ApiToken.issue!(user: user, name: "old")
    post settings_emails_path, params: { email: "me@example.com", name: "Another" }
    verify("me@example.com", name: "Fourth")
    post primary_settings_email_path(second)
    delete settings_email_path(third)
    delete settings_api_token_path(token)
    delete settings_sessions_path
    patch settings_update_current_password_path, params: { password: "newsecret", password_confirmation: "typo" }
    patch settings_mailbox_path, params: { password: "short", password_confirmation: "short" }
    google("link=1", uid: "mine", email: "me@example.com")
    delete session_path
    expect(user.aliases.pluck(:name)).to include("Another", "Fourth")
    expect(user.person.reload.default_alias).to eq(second)
    expect(mails).to be_empty
  end

  describe "the recipient" do
    it "is the address that was verified first when the primary one was not verified" do
      archive = create(:alias, person: user.person, email: "archive@example.com")
      user.person.update!(default_alias: archive)
      change_password
      expect(mails.map(&:recipient)).to eq([ "me@example.com" ])
    end

    it "can have been verified with another name" do
      archive = create(:alias, person: user.person, name: "Archive", email: "WORK@example.com")
      user.person.update!(default_alias: archive)
      change_password
      expect(mails.map(&:recipient)).to eq([ "work@example.com" ])
    end

    it "is nobody without a verified address" do
      user.aliases.update_all(verified_at: nil)
      change_password
      expect(response).to redirect_to(settings_password_path)
      expect(mails).to be_empty
    end
  end

  describe "changes by an admin" do
    let(:admin) { create(:user, admin: true) }
    let(:source) { create(:person) }

    it "send one about an address, only the first time" do
      sign_in_as(admin)
      2.times { post add_email_admin_user_path(user), params: { email: "new@example.com" } }
      expect(mails.map(&:recipient)).to eq([ "me@example.com" ])
      expect(mails.first.body).to include("An administrator added the address new@example.com")
      expect(admin.reload.address_change_times).to be_empty
    end

    it "send one about a merge that changes the primary address" do
      create(:alias, person: source, name: "Real Name", email: "merged@example.com", sender_count: 50)
      result = PersonMergeService.new(source_person: source, target_person: user.person, merged_by: admin).call
      expect(result.success?).to be(true)
      expect(mails.map(&:recipient)).to eq([ "me@example.com" ])
      expect(mails.first.body).to include("An administrator changed the profile", "to merged@example.com")
      expect(mails.first.body).not_to include("Later mails")
    end

    it "send none about a merge that does not" do
      create(:message, sender: address, sender_person_id: user.person_id)
      address.update_columns(sender_count: 9)
      create(:alias, person: source, name: "Noname", email: "merged@example.com")
      PersonMergeService.new(source_person: source, target_person: user.person, merged_by: admin).call
      expect(mails).to be_empty
    end

    it "send one about a split that changes the primary address" do
      archive = create(:alias, person: user.person, name: "Wrong", email: "wrong@example.com", sender_count: 5)
      user.person.update!(default_alias: archive)
      result = PersonSplitService.new(person: user.person, emails: [ "wrong@example.com" ]).call
      expect(result.success?).to be(true)
      expect(mails.map(&:recipient)).to eq([ "me@example.com" ])
      expect(mails.first.body).to include("from wrong@example.com")
    end
  end

  describe "the limits" do
    def fill(column) = user.update_columns(column => Array.new(20) { |i| (50 - i).minutes.ago })

    {
      "adding an address" => -> { verify("new@example.com") },
      "another primary address" => -> { post primary_settings_email_path(work) },
      "connecting a login" => -> { google("link=1", email: "me@example.com") },
      "sending with a new login" => -> { google("send=1", email: "me@example.com") },
      "sending that adds the address again" => lambda {
        create(:identity, user: user, uid: "removed", email: "removed@example.com")
        google("send=1", uid: "removed", email: "removed@example.com")
      }
    }.each do |name, request|
      it "counts #{name} once, only in the first one", :aggregate_failures do
        fill(:token_change_times)
        instance_exec(&request)
        expect(user.reload.address_change_times.size).to eq(1)
        expect(user.token_change_times.size).to eq(20)
        expect(mails.count).to eq(1)
      end

      it "refuses #{name} when the first one is full", :aggregate_failures do
        fill(:address_change_times)
        primary = user.person.default_alias_id
        expect { instance_exec(&request) }.not_to change { [ user.aliases.count, Identity.with_stored_tokens.count, mails.count ] }
        expect(flash[:alert]).to match(/possible again after \d\d:\d\d UTC/)
        expect(user.person.reload.default_alias_id).to eq(primary)
        expect(user.reload.address_change_times.size).to eq(20)
      end
    end

    {
      "an API token" => -> { post settings_api_tokens_path, params: { name: "laptop" } },
      "a reviewer token" => -> { post settings_agentic_reviewer_tokens_path(reviewer), params: { name: "ci" } },
      "sending with a connected login" => -> { google("send=1", uid: "mine", email: "me@example.com") }
    }.each do |name, request|
      it "counts #{name} once, only in the second one", :aggregate_failures do
        fill(:address_change_times)
        instance_exec(&request)
        expect(user.reload.token_change_times.size).to eq(1)
        expect(user.address_change_times.size).to eq(20)
        expect(mails.count).to eq(1)
      end

      it "refuses #{name} when the second one is full", :aggregate_failures do
        fill(:token_change_times)
        expect { instance_exec(&request) }.not_to change { [ ApiToken.count, Identity.with_stored_tokens.count, mails.count ] }
        expect(flash[:alert]).to match(/possible again after \d\d:\d\d UTC/)
      end
    end

    it "do not stop the owner from ending access", :aggregate_failures do
      fill(:address_change_times)
      fill(:token_change_times)
      token, = ApiToken.issue!(user: user, name: "old")
      delete settings_api_token_path(token)
      delete address_settings_email_path(work)
      change_password
      patch settings_mailbox_path, params: { password: "mail secret one", password_confirmation: "mail secret one" }
      delete settings_identity_path(identity)
      expect(token.reload.revoked_at).to be_present
      expect(mails.count).to eq(4)
      expect(user.reload.address_change_times.size + user.token_change_times.size).to eq(40)
    end

    it "keep a verification link usable and open again after an hour" do
      fill(:address_change_times)
      raw = verify("new@example.com")
      expect(flash[:alert]).to include("The link in the mail can still be used")
      expect(UserToken.find_usable(raw)).to be_present
      travel 11.minutes do
        post verification_path, params: { token: raw }
        expect(user.verified_address?("new@example.com")).to be(true)
      end
    end
  end

  it "is enqueued after the commit, without the address" do
    expect { change_password }.to have_enqueued_job(AccessMailJob).once
    expect(enqueued_jobs.last[:args]).to eq([ mails.first.id ])
  end

  it "keeps the change and the mail when it can not be enqueued" do
    allow(AccessMailJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError)
    change_password
    expect(response).to redirect_to(settings_password_path)
    expect(mails.count).to eq(1)

    allow(AccessMailJob).to receive(:perform_later).and_call_original
    expect { ForgottenAccessMailsJob.perform_now }.not_to have_enqueued_job(AccessMailJob)
    travel(2.hours) { expect { ForgottenAccessMailsJob.perform_now }.to have_enqueued_job(AccessMailJob).with(mails.first.id) }
  end
end
