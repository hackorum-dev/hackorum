module FeatureGroupsHelper
  VERSION_ROLES = { "new" => "new (LLM)", "improved" => "improvement (LLM)" }.freeze

  def feature_version_line(version)
    [ "PostgreSQL #{version.major}", version.status, feature_version_summary(version) ].compact_blank.join(" - ")
  end

  def feature_version_summary(version)
    d = version.details || {}
    changes = d["changes"].to_i
    parts = [ (VERSION_ROLES[version.role] if version.status == "shipped"), d["size"] ]
    if changes.positive?
      parts << pluralize(changes, "commit")
      parts << feature_lines_text(d["lines_added"], d["lines_removed"])
    end
    parts.compact_blank.join(" - ")
  end

  def feature_group_endorsers(group)
    User.where(id: WikiEdit.domain("tree").where(feature_group_id: group.id).endorsing_since(group.edited_at).select(:user_id))
        .order(:username).to_a
  end

  def feature_group_user_agrees?(group, user)
    WikiEdit.domain("tree").where(feature_group_id: group.id).endorsing_since(group.edited_at).exists?(user_id: user.id)
  end

  def feature_group_status(group, endorsers)
    names = endorsers.map { |u| wiki_user_name(u) }.join(", ")
    return "Not checked by people yet" if !group.human && endorsers.empty?

    group.human ? "Edited by people#{", checked by #{names}" if endorsers.any?}" : "Checked by #{names}"
  end

  def feature_group_edit_line(edit)
    who = feature_edit_actor(edit)
    diff = edit.diff || {}
    line =
      case edit.kind
      when "agree" then "#{who} agreed"
      when "create" then "#{who} created it"
      when "rename" then "#{who} renamed it to #{diff.dig('name', 1)}"
      when "summary" then "#{who} changed the summary"
      when "move" then "#{who} moved it (#{diff.dig('level', 0)} -> #{diff.dig('level', 1)})"
      when "tree_apply" then "#{who} changed it"
      when "merge" then diff["merged_from_id"] ? "merged in #{FeatureGroup.find_by(id: diff['merged_from_id'])&.name}" : "merged away"
      else edit.kind.humanize
      end
    edit.reverted_edit_id ? "reverted: #{line}" : line
  end

  private

  def feature_lines_text(added, removed)
    return "lines unknown" if added.nil? && removed.nil?

    "+#{feature_count_text(added.to_i)} / -#{feature_count_text(removed.to_i)} lines"
  end

  def feature_count_text(n)
    return n.to_s if n < 1000

    "#{(n / 1000.0).round(1).to_s.delete_suffix('.0')}k"
  end
end
