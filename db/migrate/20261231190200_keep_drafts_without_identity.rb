class KeepDraftsWithoutIdentity < ActiveRecord::Migration[8.0]
  def up
    change_column_null :outgoing_drafts, :identity_id, true
    remove_foreign_key :outgoing_drafts, :identities
    add_foreign_key :outgoing_drafts, :identities, on_delete: :nullify
  end

  # a draft whose login is gone can not get one back
  def down
    remove_foreign_key :outgoing_drafts, :identities
    add_foreign_key :outgoing_drafts, :identities
    change_column_null :outgoing_drafts, :identity_id, false
  end
end
