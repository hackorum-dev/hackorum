module Classify
  module Scope
    def self.window_tag = ENV.fetch("CLASSIFY_WINDOW_TAG", "REL_10_BETA1")

    def self.topics
      Topic.active.where(id: TopicMailingList.joins(:mailing_list)
                                             .where(mailing_lists: { identifier: LISTS })
                                             .select(:topic_id))
    end

    def self.window_start
      ReleaseTag.find_by!(name: window_tag).released_at
    end

    def self.in_window
      topics.where("topics.last_message_at >= ?", window_start)
    end
  end
end
