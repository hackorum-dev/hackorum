FactoryBot.define do
  factory :agentic_review_finding do
    agentic_review
    sequence(:position)
    category { "bug" }
    color { "red" }
    sequence(:text) { |n| "Finding #{n}" }
    status { "open" }
  end
end
