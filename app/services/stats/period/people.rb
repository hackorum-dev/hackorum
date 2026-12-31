module Stats
  class Period
    # One row per person credited on a scope commit, authors per Authorship.
    class People
      def initialize(period)
        @period = period
        @scopes = period.scopes
      end

      def to_h
        rows = build_rows
        { rows: rows,
          totals: { authors: rows.count { |r| r[:authored].positive? }, reviewers: rows.count { |r| r[:reviewed].positive? }, people: rows.size } }
      end

      private

      def commit_ids = @scopes.commit_ids

      def build_rows
        authored = @scopes.authorship.pairs.group_by(&:last).transform_values { |pairs| pairs.map(&:first).uniq.size }
        reviewed = CommitPerson.credited.where(commit_id: commit_ids, role: "reviewer").where.not(person_id: nil)
                               .group(:person_id).distinct.count(:commit_id)
        committed = CommitPerson.parsed.where(commit_id: commit_ids, role: CommitPerson::COMMITTER).where.not(person_id: nil)
                                .group(:person_id).distinct.count(:commit_id)
        ids = (authored.keys + reviewed.keys + committed.keys).compact.uniq
        mail = Message.where(topic_id: @scopes.threads.select(:id), sender_person_id: ids).group(:sender_person_id)
                      .pluck(:sender_person_id, Arel.sql("COUNT(*)"), Arel.sql("COUNT(DISTINCT topic_id)"))
                      .to_h { |id, n, t| [ id, [ n, t ] ] }
        affiliations = Affiliations.new(@period.companies? ? ids : [])
        committers = @scopes.committer_ids.to_set
        since = @scopes.committer_since
        people = ::Person.includes(:default_alias).where(id: ids).index_by(&:id)
        ::Person.preload_public_visibility(people.values)
        ids.filter_map do |id|
          person = people[id] or next
          { id: id, name: person.display_name, email: person.public_email,
            company: affiliations.company_for(id, @period.end_at), committer: committers.include?(id), committer_since: since[id],
            authored: authored.fetch(id, 0), reviewed: reviewed.fetch(id, 0), committed: committed.fetch(id, 0),
            messages: mail.dig(id, 0) || 0, threads: mail.dig(id, 1) || 0 }
        end
      end
    end
  end
end
