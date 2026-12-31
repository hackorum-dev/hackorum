module DraftSidebarLoader
  extend ActiveSupport::Concern

  private

  def load_sidebar_drafts(topic)
    numbers = topic.messages.order(:created_at).pluck(:id)
                            .each_with_index.to_h { |id, i| [ id, i + 1 ] }
    drafts = current_user.outgoing_drafts
                         .where.not(status: OutgoingDraft::STATUS_SENT)
                         .where(topic_id: topic.id)
                         .to_a
                         .sort_by { |d| numbers[d.reply_to_message_id] || Float::INFINITY }
    parents = topic.messages.metadata.where(id: drafts.map(&:reply_to_message_id))
                   .preload(:sender, sender_person: :default_alias).index_by(&:id)
    Person.preload_safe_public_names(parents.values.filter_map(&:sender_person))
    drafts.each do |draft|
      draft.association(:reply_to_message).target = parents[draft.reply_to_message_id]
    end
    [ drafts, numbers ]
  end
end
