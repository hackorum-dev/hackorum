module Lineage
  # One-off: verdicts had a single author field. Reopens commits whose message
  # credits several authors ("X and Y, reviewed by Z") so an update run can
  # fill co_authors. Only commits without trailer authors use llm credits.
  class CoAuthorRecheck
    SPLIT = /\s*,\s*(?:and\s+)?|\s+and\s+|\s*&\s*/i
    STOP = /,?\s+(?:reviewed|review|per|with|based|thanks|tested|reported|after|following)\b|[;:()]|(?<![A-Z])\.(?=\s|\z)|\z/i
    PATCH_BY = /\b(?:patch|patches|code|work)\s+(?:by|from)\s+/i
    SELF = %w[me myself].freeze

    def rows
      @rows ||= begin
        authored = CommitPerson.parsed.where(role: CommitterReviewer::AUTHOR_ROLES).select(:commit_id)
        verdicts = CommitVerdict.where("patchset_run_id IN (#{MultithreadRepair::CURRENT})")
                                .where(verdict: CommitVerdict::COMMITTED).where("commit_verdicts.co_authors = '[]'::jsonb")
                                .where.not(commit_id: authored)
                                .where(topic_id: Topic.active.select(:id))
                                .pluck(:commit_id, :topic_id)
        commits = Commit.where(id: verdicts.map(&:first)).select(:id, :body, :committer_name).index_by(&:id)
        names = sender_names(verdicts.map(&:last).uniq)
        verdicts.filter_map do |commit_id, topic_id|
          commit = commits[commit_id]
          known = names.fetch(topic_id, Set.new) | [ key(commit.committer_name) ]
          credited = credited_names(commit.body, known)
          [ topic_id, commit_id, credited ] if credited.size >= 2
        end
      end
    end

    def plan
      topics = rows.map(&:first).uniq
      avg = PatchsetRun.done.where(mode: "update").average(:input_tokens).to_f
      { commits: rows.map { |r| r[1] }.uniq.size, topics: topics.size, est_input_tokens: (avg * topics.size).round }
    end

    def samples(n = 5) = rows.sample(n, random: Random.new(1))

    def apply!
      open = LineageRecheck.open.pluck(:topic_id, :commit_id).to_set
      fresh = rows.map { |t, c, _| [ t, c ] }.uniq.reject { |pair| open.include?(pair) }
      now = Time.current
      LineageRecheck.insert_all(fresh.map { |t, c| { topic_id: t, commit_id: c, created_at: now } }) if fresh.any?
      fresh.size
    end

    # names of a credit line, when every part of it is a known name
    def credited_names(body, known)
      paragraphs = body.to_s.split(/\n\s*\n/).map do |p|
        p.lines.take_while { |l| !l.chomp.match?(CommitImport::TrailerParser::TRAILER_RE) }.join.gsub(/\s+/, " ").strip
      end.reject(&:empty?)
      heads = [ paragraphs.last.to_s ] + paragraphs.join(" ").split(PATCH_BY).drop(1)
      heads.map { |text| names_in(text[/\A.*?(?=#{STOP})/o].to_s, known) }.max_by(&:size) || []
    end

    private

    def names_in(head, known)
      parts = head.split(SPLIT).map(&:strip).reject(&:empty?)
      return [] unless parts.size >= 2 && parts.all? { |p| SELF.include?(p.downcase) || known.include?(key(p)) }

      parts.uniq { |p| SELF.include?(p.downcase) ? :self : key(p) }
    end

    def sender_names(topic_ids)
      topic_ids.each_slice(500).each_with_object({}) do |ids, acc|
        Message.where(topic_id: ids).joins(:sender)
               .joins("LEFT JOIN people ON people.id = messages.sender_person_id")
               .joins("LEFT JOIN aliases display ON display.id = people.default_alias_id")
               .distinct.pluck(:topic_id, "aliases.name", "display.name")
               .each { |t, *ns| (acc[t] ||= Set.new).merge(ns.compact.map { |n| key(n) }) }
      end
    end

    def key(name) = I18n.transliterate(name.to_s).downcase.gsub(/[^a-z0-9]+/, " ").strip
  end
end
