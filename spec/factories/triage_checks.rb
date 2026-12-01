FactoryBot.define do
  factory :triage_check do
    triage_run
    topic { triage_run.topic }
    version { "17" }
    flavor { "debug" }
    outcome { "fail" }
    sha { SecureRandom.hex(20) }
    checked_at { Time.current }
  end
end
