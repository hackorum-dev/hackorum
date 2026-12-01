module Triage
  BOT_USERNAME = "hackorum-triage".freeze
  REPRO_TAGS = %w[reproduced not-reproduced repro-unclear repro-not-possible].freeze
  VERDICT_TAGS = %w[confirmed-bug already-fixed likely-not-a-bug needs-info multi-report].freeze
  IMPACT_TAGS = %w[impact-high impact-medium impact-low].freeze
  FLAG_TAGS = %w[hardening regression has-test].freeze
  TAGS = (REPRO_TAGS + VERDICT_TAGS + IMPACT_TAGS + FLAG_TAGS).freeze

  def self.bot_user
    User.find_by!(username: BOT_USERNAME)
  end

  # nil until setup ran
  def self.bot_user_id
    User.where(username: BOT_USERNAME).pick(:id)
  end

  def self.publish?
    ENV["TRIAGE_PUBLISH"] == "1"
  end

  def self.ready?
    bot_user_id.present? && GlobalTag.active.where(name: TAGS).count == TAGS.size
  end
end
