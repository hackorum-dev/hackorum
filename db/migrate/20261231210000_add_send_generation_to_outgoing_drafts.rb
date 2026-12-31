class AddSendGenerationToOutgoingDrafts < ActiveRecord::Migration[8.0]
  def change
    add_column :outgoing_drafts, :send_generation, :bigint, default: 0, null: false
  end
end
