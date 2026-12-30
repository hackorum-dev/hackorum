FactoryBot.define do
  factory :team_invitation do
    team
    user
    inviter { association :user }
  end
end
