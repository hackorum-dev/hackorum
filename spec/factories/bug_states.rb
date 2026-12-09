FactoryBot.define do
  factory :bug_state do
    topic
    verdict { "confirmed_bug" }
    impact { "low" }
    effect { "error" }
    affected_versions { [ "17" ] }
  end
end
