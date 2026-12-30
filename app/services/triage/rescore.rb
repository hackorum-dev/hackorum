module Triage
  # applies impact ratings scored outside a triage run to the current run of each topic
  module Rescore
    LEVELS = %w[high medium low].freeze
    REACHES = %w[ordinary specific contrived].freeze
    EFFECTS = %w[corruption wrong_results crash error cosmetic].freeze

    module_function

    def apply!(entries, label:)
      entries.each_with_object(Hash.new(0)) { |entry, counts| counts[apply_one!(entry, label:)] += 1 }
    end

    # entry: topic_id, before {effect, reach, level, hardening}, effect, reach, level, hardening {is, reason}, rationale
    def apply_one!(entry, label:)
      run = TriageRun.transaction do
        run = TriageRun.current(entry["topic_id"])&.lock!
        return :held if TriageHold.active.exists?(topic_id: entry["topic_id"])

        check!(entry)
        return :no_run unless run&.verdict == "confirmed_bug" && run.result["impact"].is_a?(Hash)
        return :stale unless snapshot(run.result) == entry["before"]
        return :unchanged if snapshot(rescored(run.result, entry)) == entry["before"]

        previous = Bugs::Values.from_run(run)
        run.update!(result: rescored(run.result, entry).merge("impact_history" => history(run.result, label)),
                    impact: entry["level"], hardening: entry.dig("hardening", "is"))
        Bugs::Seed.from_run!(run, previous:)
        run
      end
      Bugs::BotTags.publish!(run)
      :applied
    end

    def snapshot(result)
      result["impact"].slice("effect", "reach", "level").merge("hardening" => result.dig("hardening", "is") == true)
    end

    def rescored(result, entry)
      impact = result["impact"].merge(entry.slice("effect", "reach", "level", "rationale"))
      result.merge("impact" => impact, "hardening" => entry["hardening"].slice("is", "reason"))
    end

    def history(result, label)
      Array(result["impact_history"]) + [ { "label" => label, "impact" => result["impact"], "hardening" => result["hardening"] } ]
    end

    def check!(entry)
      ok = EFFECTS.include?(entry["effect"]) && REACHES.include?(entry["reach"]) && LEVELS.include?(entry["level"]) &&
           entry["hardening"].is_a?(Hash) && [ true, false ].include?(entry["hardening"]["is"]) &&
           entry["rationale"].to_s.strip.present? && entry["before"].is_a?(Hash)
      raise ArgumentError, "bad rescore entry for topic #{entry['topic_id']}" unless ok
    end
  end
end
