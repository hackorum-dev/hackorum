class BotGuard
  module Metrics
    def self.request(tier) = increment(:bot_guard_requests_total, tier: tier.to_s)

    def self.shed(reason, tier: nil) = increment(:bot_guard_shed_total, reason: reason.to_s, tier: tier.to_s)

    def self.flag = increment(:bot_guard_flags_total, {})

    def self.verify(result) = increment(:bot_guard_verifications_total, result: result.to_s)

    def self.increment(name, tags)
      return unless Hackorum::Metrics.enabled?

      Yabeda.hackorum.public_send(name).increment(tags)
    end
  end
end
