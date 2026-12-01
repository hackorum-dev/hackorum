FactoryBot.define do
  factory :triage_run do
    topic
    status { "done" }
    phase { "first" }
    worker { "test" }
    started_at { 10.minutes.ago }
    finished_at { Time.current }
  end
end
