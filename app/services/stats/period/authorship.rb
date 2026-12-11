module Stats
  class Period
    # Who authored each scope commit: every credited author row, else the
    # committer. An llm row naming the committer is no credit. An unresolved
    # author gives a nil person, never the committer.
    class Authorship
      COMMITTER_JOIN = <<~SQL.squish.freeze
        LEFT JOIN LATERAL (SELECT person_id FROM commit_people cp WHERE cp.commit_id = commits.id
          AND cp.source = 'parsed' AND cp.role = 'committer' ORDER BY cp.id LIMIT 1) committer ON true
      SQL
      AUTHOR_JOIN = <<~SQL.squish.freeze
        LEFT JOIN commit_people author ON author.commit_id = commits.id AND author.role IN ('author', 'co_author')
          AND (author.source = 'parsed' OR (author.source = 'llm' AND author.person_id IS DISTINCT FROM committer.person_id))
      SQL

      def initialize(scopes)
        @scopes = scopes
      end

      # [[commit_id, person_id]], one per author
      def pairs
        @pairs ||= rows.map { |cid, committer, row_id, pid| [ cid, row_id ? pid : committer ] }.uniq
      end

      # commit_id => person_id, one author per commit (parsed first, then
      # lowest id) so per-author counts add up to the commit count
      def primary
        @primary ||= rows.each_with_object({}) { |(cid, committer, row_id, pid), out| out[cid] = row_id ? pid : committer unless out.key?(cid) }
      end

      private

      def rows
        @rows ||= @scopes.commits.joins(COMMITTER_JOIN).joins(AUTHOR_JOIN)
                         .order(Arel.sql("commits.id, author.source = 'parsed' DESC, author.id"))
                         .pluck(Arel.sql("commits.id"), Arel.sql("committer.person_id"), Arel.sql("author.id"), Arel.sql("author.person_id"))
      end
    end
  end
end
