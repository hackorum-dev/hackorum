FactoryBot.define do
  factory :wiki_edit do
    domain { WikiEdit::GROUP_KINDS.include?(kind) ? "classification" : "bug" }
    topic
    user
    kind { "agree" }
  end
end
