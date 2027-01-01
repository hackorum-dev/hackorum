module Classify
  LISTS = %w[pgsql-hackers pgsql-bugs pgsql-docs].freeze
  BOT_USERNAME = "hackorum-bot"
  KIND_TAGS = %w[feature performance bug refactor docs tests-build discussion].freeze
  SIZE_TAGS = %w[major moderate minor].freeze
  OUTCOME_TAGS = %w[not-a-bug].freeze
  SIZED_KINDS = %w[feature performance].freeze
  ENHANCEMENT_TAG = "enhancement".freeze
  TAGS = (KIND_TAGS + SIZE_TAGS + OUTCOME_TAGS + [ ENHANCEMENT_TAG ]).freeze
  MODEL = "gpt-6.2-sol".freeze
  EFFORT = "medium".freeze

  def self.bot_user
    User.find_by!(username: BOT_USERNAME)
  end

  # nil until setup ran
  def self.bot_user_id
    User.where(username: BOT_USERNAME).pick(:id)
  end

  def self.kind(tags)
    (tags & KIND_TAGS).first
  end

  def self.enhancement?(tags)
    tags.include?(ENHANCEMENT_TAG)
  end

  def self.size(tags)
    (tags & SIZE_TAGS).first
  end
end
