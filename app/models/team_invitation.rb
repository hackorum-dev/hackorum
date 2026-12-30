# frozen_string_literal: true

# An open invitation gives nothing to the team or to the user,
# accepting or declining removes it. See TeamRoster.
class TeamInvitation < ApplicationRecord
  belongs_to :team
  belongs_to :user
  belongs_to :inviter, class_name: "User", optional: true
end
