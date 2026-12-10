module Classify
  class Setup
    Error = Class.new(StandardError)

    DESCRIPTIONS = {
      "feature" => "New user-visible capability: syntax, options, functions, views, GUCs, tools",
      "performance" => "Faster or cheaper, no new user-facing capability",
      "bug" => "Bug report or fix, incl. fixes for recently committed features",
      "refactor" => "Cleanup, refactoring, preparatory work without user-visible effect",
      "docs" => "Documentation-only change",
      "tests-build" => "Tests, test infrastructure, CI, build system, tooling",
      "discussion" => "Process, meta or design discussion not about a code change",
      "major" => "Headline release-notes item or multi-cycle project",
      "moderate" => "Self-contained feature with clear user value, limited scope",
      "minor" => "Small addition: tab completion, one flag, wording, micro-optimization",
      "not-a-bug" => "Reported behaviour is expected, documented, user error or not our problem",
      "enhancement" => "Extends or improves a feature that already exists"
    }.freeze

    def self.call!
      new.call!
    end

    def call!
      bot = bot!

      DESCRIPTIONS.each do |name, description|
        tag = GlobalTag.find_or_create_by!(name:) do |t|
          t.created_by = bot
          t.description = description
        end
        tag.update!(managed_by: "classify", retired_at: nil)
      end
      bot
    end

    private

    def bot!
      BotAccount.ensure!(BOT_USERNAME)
    rescue BotAccount::Error => e
      raise Error, e.message
    end
  end
end
