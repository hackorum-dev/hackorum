FactoryBot.define do
  factory :triage_link do
    transient { pair { create_list(:topic, 2).map(&:id).sort } }
    topic_id { pair[0] }
    other_topic_id { pair[1] }
    evidence { "judged" }
    source { "agent" }
  end
end
