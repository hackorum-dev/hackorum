FactoryBot.define do
  factory :agentic_review do
    agentic_reviewer
    message { association(:message, is_patch_submission: true) }
    sequence(:url) { |n| "https://example.com/reviews/#{n}" }
    submitted_at { Time.current }
    reviewed_at { submitted_at }
    counts { [] }
    color { "green" }
  end
end
