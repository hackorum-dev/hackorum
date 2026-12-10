FactoryBot.define do
  factory :agentic_reviewer do
    user
    sequence(:name) { |n| "Reviewer #{n}" }
    category_colors { { "bug" => "red", "likely_bug" => "orange", "nit" => "gray" } }
  end
end
