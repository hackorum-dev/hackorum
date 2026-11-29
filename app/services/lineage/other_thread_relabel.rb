require "json"

module Lineage
  # Processors with a result schema older than other_thread answered
  # not_this_thread for commits that came from a linked thread, and said so.
  class OtherThreadRelabel
    FROM_PATCHSET = %w[as_is modified partial].freeze
    SAYS = /schema|other[_ -]thread/i
    SENTENCE = /(?<=\.)\s+(?=\S)/
    # delimiters kept by split; the conjunction stays with the next clause
    CLAUSE = /(;\s+|,\s+(?=(?:so|but|and|which|while|making)\b)|\s+and\s+(?=is\b)|:\s+|\s+--?\s+)/

    def self.explains?(text)
      text.match?(/not_this_thread/i) ||
        (text.match?(/\bschema\b/i) && text.match?(/other[_ -]thread|lacks|permit|allow|support|available|has no|does not/i))
    end

    # drops the parts that explain not_this_thread standing in for other_thread
    def self.clean(text)
      out = text.gsub(/\s*\(([^()]*)\)/) { |m| explains?(Regexp.last_match(1)) ? "" : m }
      kept = out.split(SENTENCE).filter_map do |sentence|
        next sentence unless explains?(sentence)

        parts = sentence.split(CLAUSE)
        kept = (0...parts.size).step(2).reject { |i| explains?(parts[i]) }
        next if kept.empty?

        joined = kept.each_with_index.map { |i, n| n.zero? ? parts[i] : parts[i - 1] + parts[i] }.join
        joined = joined.sub(/[\s,;:.]+\z/, "") + "."
        joined[0].upcase + joined[1..]
      end
      result = kept.join(" ").squeeze(" ").strip
      result.empty? ? text : result
    end

    # -> [[verdict, :relabel | :recheck]]
    def rows
      @rows ||= CommitVerdict.where("patchset_run_id IN (#{MultithreadRepair::CURRENT})")
                             .where(verdict: "not_this_thread").includes(:commit, :patchset_run, :topic)
                             .filter_map { |v| (action = action_for(v)) && [ v, action ] }
    end

    def plan
      relabel = picked(:relabel)
      { relabel: relabel.size, recheck: picked(:recheck).size, topics: rows.map { |v, _| v.topic_id }.uniq.size,
        evidence_cleaned: relabel.count { |v| self.class.clean(v.evidence.to_s) != v.evidence.to_s } }
    end

    def samples(n)
      picked(:relabel).filter_map { |v| [ v.evidence, self.class.clean(v.evidence.to_s) ] if self.class.clean(v.evidence.to_s) != v.evidence.to_s }
                      .first(n)
    end

    def apply!(log: nil)
      relabel = picked(:relabel)
      fresh = []
      CommitVerdict.transaction do
        relabel.group_by(&:patchset_run).each do |run, list|
          log&.puts(JSON.generate(run_id: run.id, raw_result_was: run.raw_result,
                                  verdicts: list.map { |v| { id: v.id, sha: v.commit.sha, evidence_was: v.evidence } }))
          list.each { |v| v.update_columns(verdict: "other_thread", evidence: self.class.clean(v.evidence.to_s)) }
          patch_raw!(run, list)
        end
        open = LineageRecheck.open.pluck(:topic_id, :commit_id).to_set
        fresh = picked(:recheck).map { |v| [ v.topic_id, v.commit_id ] }.uniq.reject { |pair| open.include?(pair) }
        now = Time.current
        LineageRecheck.insert_all(fresh.map { |t, c| { topic_id: t, commit_id: c, created_at: now } }) if fresh.any?
      end
      { relabeled: relabel.size, rechecks: fresh.size }
    end

    private

    def picked(action) = rows.filter_map { |v, a| v if a == action }

    def action_for(v)
      threads = other_threads(v)
      return if threads.empty?

      evidence = v.evidence.to_s
      cited = threads.any? do |t|
        FROM_PATCHSET.include?(t["verdict"]) && t["source_message_id"] && evidence.include?("[topic:#{t['topic_id']}]")
      end
      return :relabel if cited || evidence.match?(SAYS)

      :recheck if v.topic.merged_into_topic_id.nil?
    end

    def other_threads(v)
      sha = v.commit.sha
      candidate = Array(v.patchset_run.bundle_index&.dig("candidates"))
                  .find { |c| c["sha"] == sha || Array(c["backports"]).include?(sha) }
      Array(candidate&.dig("other_threads"))
    end

    def patch_raw!(run, list)
      evidence = list.to_h { |v| [ v.commit.sha, v.evidence ] }
      raw = run.raw_result.deep_dup
      [ raw, raw["update"] ].compact.flat_map { |r| Array(r["verdicts"]) + Array(r["extra_commits"]) }.each do |e|
        next unless e["verdict"] == "not_this_thread" && evidence.key?(e["sha"])

        e["verdict"] = "other_thread"
        e["evidence"] = evidence[e["sha"]]
      end
      run.update_columns(raw_result: raw)
    end
  end
end
