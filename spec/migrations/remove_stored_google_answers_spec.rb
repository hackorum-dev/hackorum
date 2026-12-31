require "rails_helper"
require Rails.root.join("db/migrate/20261231180000_remove_stored_google_answers")

RSpec.describe RemoveStoredGoogleAnswers do
  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(direction) }
    Identity.reset_column_information
  end

  after { Identity.reset_column_information }

  it "replaces the answer in failed drafts and keeps their state and version" do
    user = create(:user)
    failed = create(:outgoing_draft, user: user, last_send_error: '{"error":"invalid_grant"}', rfc_message_id: "<a@x>")
    fine = create(:outgoing_draft, user: user)
    before = [ failed, fine ].map { |d| d.reload.updated_at }

    migrate(:down)
    Identity.update_all(raw_info: "profile", last_send_error: "answer")
    migrate(:up)

    expect(Identity.column_names).not_to include("raw_info", "last_send_error")
    expect(failed.reload).to be_failed
    expect(failed).to have_attributes(rfc_message_id: "<a@x>", last_send_error: SendOutgoingMessageJob::IN_DOUBT)
    expect(fine.reload.last_send_error).to be_nil
    expect([ failed, fine ].map(&:updated_at)).to eq(before)

    shown = ApplicationController.render(partial: "drafts/composer", locals: { draft: failed })
    expect(shown).to include("may have gone out")
    expect(shown).not_to include("invalid_grant")
  end
end
