FactoryBot.define do
  factory :triage_commit do
    triage_run
    topic { triage_run.topic }
    role { "fix" }
    found_by { "agent" }
    sha { SecureRandom.hex(20) }
    version { "master" }
  end
end
