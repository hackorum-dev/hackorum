module Wiki
  module Notifier
    module_function

    TYPES = { "bug" => "bug_changed", "classification" => "classification_changed", "tree" => "feature_changed" }.freeze

    def call(edit, domain = edit.domain)
      ids = Log.rows_for(domain, topic_id: edit.topic_id, feature_group_id: edit.feature_group_id).endorsing_since(nil)
               .where("wiki_edits.id < ?", edit.id).where.not(user_id: [ nil, edit.user_id ])
               .distinct.pluck(:user_id)
      users = User.where(id: ids).reject(&:bot?)
      users = users.select(&:admin?) if domain == "bug" && !bug_visible?(edit)
      payload = edit.topic_id ? { topic_id: edit.topic_id } : { feature_group_id: edit.feature_group_id }
      users.each do |user|
        Activity.create!(user: user, activity_type: TYPES.fetch(domain), subject: edit, payload: payload)
      end.size
    end

    def bug_visible?(edit)
      anon = Bugs::Visibility.new(nil)
      other_id = edit.diff["other_topic_id"]
      anon.visible?(edit.topic_id) && (other_id.nil? || anon.visible?(other_id))
    end
  end
end
