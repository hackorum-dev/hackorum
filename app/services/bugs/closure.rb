module Bugs
  module Closure
    STATES = %w[fixed closed likely_closed open].freeze
    STEPS = %w[fixed commitfest patch discussed no_reply].freeze
    CLOSING_VERDICTS = %w[likely_not_a_bug already_fixed].freeze

    module_function

    def state_sql
      verdicts = CLOSING_VERDICTS.map { |v| "'#{v}'" }.join(", ")
      <<~SQL.squish
        CASE
          WHEN bt.fixed_at IS NOT NULL THEN 'fixed'
          WHEN bug_states.verdict IN (#{verdicts}) AND (#{confirmed_at_sql}) IS NOT NULL THEN 'closed'
          WHEN bug_states.verdict IN (#{verdicts}) THEN 'likely_closed'
          ELSE 'open'
        END
      SQL
    end

    def step_sql
      <<~SQL.squish
        CASE
          WHEN bt.fixed_at IS NOT NULL THEN 'fixed'
          WHEN bt.in_commitfest THEN 'commitfest'
          WHEN bt.has_patch THEN 'patch'
          WHEN bt.has_replies THEN 'discussed'
          ELSE 'no_reply'
        END
      SQL
    end

    def confirmed_at_sql
      kinds = WikiEdit::HUMAN_KINDS["bug"].map { |k| "'#{k}'" }.join(", ")
      <<~SQL.squish
        (SELECT MIN(be.created_at) FROM wiki_edits be
         WHERE be.topic_id = bug_states.topic_id AND be.domain = 'bug' AND be.kind IN (#{kinds})
           AND be.endorses AND be.user_id IS NOT NULL
           AND be.created_at >= COALESCE((SELECT MAX(ve.created_at) FROM wiki_edits ve
                                          WHERE ve.topic_id = bug_states.topic_id AND ve.domain = 'bug' AND ve.kind = 'edit'
                                            AND ve.diff ->> 'verdict' IS NOT NULL), '-infinity'))
      SQL
    end

    def join(rel)
      rel.joins("LEFT JOIN bug_threads bt ON bt.topic_id = bug_states.topic_id")
    end
  end
end
