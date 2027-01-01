module Wiki
  module Limits
    class Reached < StandardError; end

    NAME = 80
    SUMMARY = 500
    VERSIONS = 30
    VERSION = 10
    EDITS = 200
    EDITS_WITHIN = 60.minutes
    NODES = 20
    NODES_WITHIN = 24.hours

    module_function

    # once for a whole request: one edit can write several entries
    def check!(user)
      return if user.admin?
      return if WikiEdit.where(user_id: user.id, created_at: EDITS_WITHIN.ago..).count < EDITS

      raise Reached, "You reached the limit of #{EDITS} changes in #{EDITS_WITHIN.in_minutes.to_i} minutes. Try again later."
    end

    def nodes_problem(user)
      return if user.admin?
      return if WikiEdit.where(user_id: user.id, domain: "tree", kind: "create", created_at: NODES_WITHIN.ago..).count < NODES

      "You reached the limit of #{NODES} new areas and features in #{NODES_WITHIN.in_hours.to_i} hours. Try again later."
    end
  end
end
