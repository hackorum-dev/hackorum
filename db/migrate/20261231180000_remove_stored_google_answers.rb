class RemoveStoredGoogleAnswers < ActiveRecord::Migration[8.0]
  def up
    # a dropped column stays in the row on disk, an update writes a new row
    execute "UPDATE identities SET raw_info = NULL, last_send_error = NULL WHERE raw_info IS NOT NULL OR last_send_error IS NOT NULL"
    remove_column :identities, :raw_info
    remove_column :identities, :last_send_error

    # updated_at stays, it is the version of the draft
    execute <<~SQL
      UPDATE outgoing_drafts
      SET last_send_error = 'The mail may have gone out, check the list before sending again.'
      WHERE last_send_error <> ''
    SQL
  end

  def down
    add_column :identities, :raw_info, :text
    add_column :identities, :last_send_error, :text
  end
end
