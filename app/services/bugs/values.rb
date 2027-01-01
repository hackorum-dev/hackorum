module Bugs
  module Values
    VERSION = /\A(\d+(\.\d+)?|master)\z/
    TEXT_FIELDS = %w[summary impact_note].freeze
    TEXT_LIMIT = 4000

    module_function

    def from_run(run)
      {
        "verdict" => run.verdict,
        "impact" => run.impact,
        "effect" => run.result&.dig("impact", "effect"),
        "affected_versions" => sort_versions(built_only(Array(run.result&.dig("affected_versions"))))
      }
    end

    # the LLM sometimes lists a version the sandbox never built (an EOL one the reporter named)
    def built_only(list)
      list = list.map(&:to_s)
      built = TriageCheck.where(custom: false).distinct.pluck(:version)
      built.empty? ? list : list & built
    end

    def text_from_run(run)
      result = run.result || {}
      impact = result["impact"]
      note =
        if impact.is_a?(Hash)
          reach = clean_text(impact["reach"].to_s.tr("_", " "))
          parts = [ impact["rationale"], impact["production_effect"], reach.empty? ? nil : "Reach: #{reach}." ]
          parts.map { |p| clean_text(p) }.reject(&:empty?).join(" ").presence
        end
      { "summary" => clean_text(result["summary"]), "impact_note" => note }
    end

    def clean_text(str)
      str.to_s.gsub(/\r\n?/, "\n").strip
    end

    def sort_versions(list)
      list.map(&:to_s).sort_by do |v|
        nums = v.scan(/\d+/).map(&:to_i)
        nums.empty? ? [ 1, [], v ] : [ 0, nums, v ]
      end
    end

    def version_options
      sort_versions(BugState.distinct.pluck(Arel.sql("unnest(affected_versions)")))
    end

    # known: values that are fine as they are, current: what the thread has now.
    # The limits hold for everything that is not current, also for a revert.
    def normalize(attrs, known = {}, current = known)
      attrs = attrs.to_h.stringify_keys
      known = known.to_h.stringify_keys
      current = current.to_h.stringify_keys
      verdict = attrs["verdict"]
      raise ArgumentError, "bad verdict" unless BugState::VERDICTS.include?(verdict)

      impact = attrs["impact"].presence
      effect = attrs["effect"].presence
      raise ArgumentError, "bad impact" if impact && !BugState::IMPACTS.include?(impact)
      raise ArgumentError, "bad effect" if effect && !BugState::EFFECTS.include?(effect)

      versions = Array(attrs["affected_versions"]).map(&:to_s).uniq
      same_versions = versions.to_set == Array(current["affected_versions"]).to_set
      check_version_limits!(versions) unless same_versions
      bad = versions.find { |v| !VERSION.match?(v) && !Array(known["affected_versions"]).include?(v) }
      raise ArgumentError, "bad version #{bad}" if bad

      confirmed = verdict == "confirmed_bug"
      if confirmed
        was_blank = ->(field) { known["verdict"] == "confirmed_bug" && known.key?(field) && known[field].nil? }
        raise ArgumentError, "A confirmed bug needs an impact" unless impact || was_blank.call("impact")
        raise ArgumentError, "A confirmed bug needs an effect" unless effect || was_blank.call("effect")
      end
      {
        "verdict" => verdict,
        "impact" => confirmed ? impact : nil,
        "effect" => confirmed ? effect : nil,
        "affected_versions" => same_versions ? Array(current["affected_versions"]) : sort_versions(versions)
      }.merge(normalize_text(attrs, known, current))
    end

    def check_version_limits!(versions)
      raise ArgumentError, "More than #{Wiki::Limits::VERSIONS} versions" if versions.size > Wiki::Limits::VERSIONS
      return if versions.all? { |v| v.length <= Wiki::Limits::VERSION }

      raise ArgumentError, "A version is longer than #{Wiki::Limits::VERSION} characters"
    end

    def normalize_text(attrs, known, current)
      TEXT_FIELDS.each_with_object({}) do |field, out|
        next unless attrs.key?(field)

        text = clean_text(attrs[field])
        if current.key?(field) && text == clean_text(current[field])
          out[field] = current[field]
          next
        end

        label = field.humanize
        raise ArgumentError, "#{label} is longer than #{TEXT_LIMIT} characters" if text.size > TEXT_LIMIT
        raise ArgumentError, "#{label} has control or format characters" if text.match?(AgentText::ODD_IN_TEXT)

        if known.key?(field) && text == clean_text(known[field])
          out[field] = known[field]
        else
          raise ArgumentError, "Summary can not be blank" if field == "summary" && text.empty?

          out[field] = text.presence
        end
      end
    end
  end
end
