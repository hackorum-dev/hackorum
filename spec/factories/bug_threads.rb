FactoryBot.define do
  factory :bug_thread do
    topic
    reported_at { 1.day.ago }
    refreshed_at { Time.current }
  end
end
