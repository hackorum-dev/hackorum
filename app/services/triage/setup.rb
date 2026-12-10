module Triage
  class Setup
    DESCRIPTIONS = {
      "reproduced" => "The report was reproduced with a test",
      "not-reproduced" => "Case run faithfully, behaviour is correct, and we know why",
      "repro-unclear" => "Did not show, but may depend on timing, platform, data or missing details",
      "repro-not-possible" => "Can not be run here",
      "confirmed-bug" => "Real bug, still present on master or a supported branch",
      "already-fixed" => "No supported branch head shows the bug any more",
      "likely-not-a-bug" => "Agent's opinion: documented behaviour, user error or environment",
      "needs-info" => "Can not be decided without more information from the reporter",
      "multi-report" => "Thread lists several separate reports, not triaged as one",
      "impact-high" => "Matters a lot to real users: severe effect, easy to hit",
      "impact-medium" => "Matters to some users: moderate effect or only hit sometimes",
      "impact-low" => "Matters little to real users: minor effect or rarely hit",
      "hardening" => "Not a security issue, but sketchy: e.g. an unprivileged role can crash a backend",
      "regression" => "Worked in an older version, a later change broke it",
      "has-test" => "A regression test that reproduces it is attached"
    }.freeze

    def self.call!
      new.call!
    end

    def call!
      bot = BotAccount.ensure!(BOT_USERNAME)

      DESCRIPTIONS.each do |name, description|
        tag = GlobalTag.find_or_create_by!(name:) do |t|
          t.created_by = bot
          t.description = description
        end
        tag.update!(managed_by: "triage", retired_at: nil)
      end
      bot
    end
  end
end
