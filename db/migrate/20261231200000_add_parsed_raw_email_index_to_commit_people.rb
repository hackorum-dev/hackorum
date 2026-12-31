class AddParsedRawEmailIndexToCommitPeople < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  INDEX_NAME = :index_commit_people_on_person_id_and_lower_trim_raw_email

  def up
    remove_index :commit_people, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
    add_index :commit_people, "person_id, lower(trim(raw_email))",
              where: "source = 'parsed' AND raw_email IS NOT NULL",
              name: INDEX_NAME,
              algorithm: :concurrently
  end

  def down
    remove_index :commit_people, name: INDEX_NAME, algorithm: :concurrently, if_exists: true
  end
end
