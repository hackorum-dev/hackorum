class AddTextToBugStates < ActiveRecord::Migration[8.0]
  def up
    add_column :bug_states, :summary, :text
    add_column :bug_states, :impact_note, :text

    rows = select_rows(<<~SQL.squish)
      SELECT bs.id, tr.result->>'summary', tr.result->'impact'
      FROM bug_states bs JOIN triage_runs tr ON tr.id = bs.triage_run_id
    SQL
    clean = ->(str) { str.to_s.gsub(/\r\n?/, "\n").strip }
    rows.each do |id, summary, raw_impact|
      impact = raw_impact.is_a?(String) ? JSON.parse(raw_impact) : raw_impact
      note =
        if impact.is_a?(Hash)
          reach = clean.call(impact["reach"].to_s.tr("_", " "))
          parts = [ impact["rationale"], impact["production_effect"], reach.empty? ? nil : "Reach: #{reach}." ]
          parts.map { |p| clean.call(p) }.reject(&:empty?).join(" ").presence
        end
      execute("UPDATE bug_states SET summary = #{quote(clean.call(summary))}, impact_note = #{quote(note)} WHERE id = #{id.to_i}")
    end
  end

  def down
    remove_column :bug_states, :impact_note
    remove_column :bug_states, :summary
  end
end
