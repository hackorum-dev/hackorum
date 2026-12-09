FactoryBot.define do
  factory :bug_edit do
    topic
    user
    kind { "agree" }
  end
end
