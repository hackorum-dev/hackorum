module Bugs
  module Notifier
    module_function

    def call(edit)
      ids = BugEdit.where(topic_id: edit.topic_id, kind: BugEdit::HUMAN_KINDS, endorses: true)
                   .where("id < ?", edit.id).where.not(user_id: [ nil, edit.user_id ])
                   .distinct.pluck(:user_id)
      users = User.where(id: ids).reject(&:bot?)
      anon = Visibility.new(nil)
      other_id = edit.diff["other_topic_id"]
      users = users.select(&:admin?) unless anon.visible?(edit.topic_id) && (other_id.nil? || anon.visible?(other_id))
      users.each do |user|
        Activity.create!(user: user, activity_type: "bug_changed", subject: edit,
                         payload: { topic_id: edit.topic_id })
      end.size
    end
  end
end
