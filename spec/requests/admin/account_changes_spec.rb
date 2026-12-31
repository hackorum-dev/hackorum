require "rails_helper"

RSpec.describe "Admin changes of accounts", type: :request do
  let(:admin) { create(:user, username: "boss", admin: true, password: "oldsecret", password_confirmation: "oldsecret") }
  let!(:other) { create(:user, username: "other") }
  let(:mailbox) { Mailbox.grant!(user: other, login: "other") }

  before do
    create(:alias, user: admin, person: admin.person, email: "boss@example.com", verified_at: Time.current)
    post session_path, params: { email: "boss@example.com", password: "oldsecret" }
  end

  def state
    [ User, Alias, UserFeature, Mailbox, MailboxAddress, AdminEmailChange ].map do |model|
      model.order(:id).map { |row| row.attributes.except("updated_at", "session_generation") }
    end
  end

  def before_the_lock(&change)
    allow(User).to receive(:lock_accounts).and_wrap_original { |original, *users| change.call && original.call(*users) }
  end

  confirmed = {
    "giving admin rights" => -> { post toggle_admin_admin_user_path(other) },
    "adding an address" => -> { post add_email_admin_user_path(other), params: { email: "new@example.com" } },
    "adding an address to the own account" => -> { post add_email_admin_user_path(admin), params: { email: "new@example.com" } },
    "creating a mailbox" => -> { mailbox.destroy! && post(admin_mailboxes_path, params: { mailbox: { username: "other" } }) },
    "disabling a mailbox" => -> { post disable_admin_mailbox_path(mailbox) },
    "enabling a mailbox" => -> { mailbox.update_columns(disabled_at: Time.current) && post(enable_admin_mailbox_path(mailbox)) },
    "deleting a mailbox" => -> { mailbox.update_columns(disabled_at: Time.current) && delete(admin_mailbox_path(mailbox)) },
    "adding an address of a mailbox" => -> { post admin_mailbox_addresses_path(mailbox), params: { local_part: "second" } },
    "removing an address of a mailbox" => -> { delete admin_mailbox_address_path(mailbox, mailbox.addresses.find_by(login: false) || mailbox.add_alias("first")) }
  }.freeze
  features = {
    "giving a feature" => -> { post admin_user_features_path(other), params: { feature: "email_sending" } },
    "enrolling" => -> { post admin_feature_enrollments_path("email_sending"), params: { identifier: "other" } }
  }.freeze

  confirmed.each do |name, request|
    it "needs a confirmation for #{name}", :aggregate_failures do
      travel 11.minutes do
        instance_exec(&request)
        expect(response).to redirect_to(settings_confirmation_path)
        before = state
        instance_exec(&request)
        expect(state.map(&:size)).to eq(before.map(&:size))

        post settings_confirmation_path, params: { password: "oldsecret" }
        expect(response.location).to include("/admin/")
        instance_exec(&request)
        expect(response).not_to redirect_to(settings_confirmation_path)
        expect(flash[:notice]).to be_present
      end
    end
  end

  confirmed.merge(features).each do |name, request|
    it "checks the session and the rights of the admin under the lock for #{name}", :aggregate_failures do
      mailbox
      before_the_lock { User.where(id: admin.id).update_all(admin: false) }
      instance_exec(&request)
      expect(response).to redirect_to(root_path)
      expect(UserFeature.count + AdminEmailChange.count).to eq(0)
      expect(other.reload.admin).to be(false)

      User.where(id: admin.id).update_all(admin: true)
      before_the_lock { User.where(id: admin.id).update_all("session_generation = session_generation + 1") }
      instance_exec(&request)
      expect(response).to redirect_to(new_session_path)
      expect(UserFeature.count + AdminEmailChange.count).to eq(0)
      expect(other.reload.admin).to be(false)
    end
  end

  features.merge(confirmed.slice("giving admin rights", "adding an address", "adding an address of a mailbox")).each do |name, request|
    it "changes only an active account: #{name}", :aggregate_failures do
      mailbox
      before_the_lock { User.where(id: other.id).update_all(deleted_at: Time.current) }
      instance_exec(&request)
      expect(flash[:alert]).to include("not active")
      expect(UserFeature.count + AdminEmailChange.count + MailboxAddress.where(login: false).count).to eq(0)
      expect(other.reload.admin).to be(false)
    end
  end

  it "keeps an active admin", :aggregate_failures do
    post settings_deletion_path, params: { confirmation: "DELETE" }
    expect(flash[:alert]).to include("only admin of this site")

    other.update_columns(admin: true, deleted_at: Time.current)
    post settings_deletion_path, params: { confirmation: "DELETE" }
    expect(admin.reload.deleted_at).to be_nil

    other.update_columns(deleted_at: nil)
    post settings_deletion_path, params: { confirmation: "DELETE" }
    expect(admin.reload.deleted_at).to be_present
  end
end
