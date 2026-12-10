class AddManagedByToGlobalTags < ActiveRecord::Migration[8.0]
  MANAGED = {
    "classify" => { tags: Classify::TAGS, bot: Classify::BOT_USERNAME },
    "triage" => { tags: Triage::TAGS, bot: Triage::BOT_USERNAME }
  }.freeze

  def up
    add_column :global_tags, :managed_by, :string

    MANAGED.each do |manager, cfg|
      execute "UPDATE global_tags SET managed_by = #{quote(manager)} WHERE name IN (#{cfg[:tags].map { |t| quote(t) }.join(',')})"
    end

    rows = select_rows(<<~SQL.squish)
      SELECT DISTINCT n.id, n.topic_id FROM notes n
      JOIN note_tags nt ON nt.note_id = n.id
      JOIN global_tags gt ON gt.name = nt.tag AND gt.managed_by IS NOT NULL
      JOIN users u ON u.id = n.author_id
      WHERE n.global AND n.deleted_at IS NULL
        AND u.username NOT IN (#{User::BOT_USERNAMES.map { |b| quote(b) }.join(',')})
    SQL
    return if rows.empty?

    raise "#{rows.size} active global notes by people carry managed tags, resolve them first " \
          "(topic ids: #{rows.map(&:last).uniq.sort.join(', ')})"
  end

  def down
    remove_column :global_tags, :managed_by
  end
end
