module AgenticReviews
  # vN of a patchset: its 1-based place among the topic's patch messages
  module Patchsets
    Patchset = Data.define(:message_id, :version, :created_at)

    def self.versions(topic_ids)
      ids = Array(topic_ids).compact.uniq
      return {} if ids.empty?

      rows = Message.where(topic_id: ids, is_patch_submission: true)
                    .order(:topic_id, :created_at, :id)
                    .pluck(:topic_id, :id, :created_at,
                           Arel.sql("row_number() over (partition by topic_id order by created_at, id)"))
      rows.each_with_object({}) do |(topic_id, id, created_at, version), out|
        (out[topic_id] ||= []) << Patchset.new(message_id: id, version: version, created_at: created_at)
      end
    end
  end
end
