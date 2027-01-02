class AddDraftDigestToOutgoingAttempts < ActiveRecord::Migration[8.0]
  def change
    add_column :outgoing_attempts, :draft_digest, :string
  end
end
