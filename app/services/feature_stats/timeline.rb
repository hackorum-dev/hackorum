module FeatureStats
  class Timeline
    ROLES = %i[committed authored reviewed].freeze
    ROLE_KEYS = { "committer" => :committed, "author" => :authored, "reviewer" => :reviewed }.freeze
    QUARTER_SQL = "to_char(%s, 'YYYY-\"Q\"Q')".freeze

    def initialize(group, people: 14)
      @group = group
      @limit = people
    end

    def quarters
      @quarters ||= begin
        seen = (message_counts.keys.map(&:last) + role_counts.keys.map { |k| k[1] }).uniq.sort
        seen.empty? ? [] : span(seen.first, [ seen.last, quarter_of(Time.current.utc) ].max)
      end
    end

    def totals
      @totals ||= message_counts.each_with_object(Hash.new(0)) { |((_, q), n), h| h[q] += n }
    end

    def people_count
      (message_counts.keys.map(&:first) + role_counts.keys.map(&:first)).uniq.size
    end

    def rows
      @rows ||= begin
        by_person = people_cells
        ranked = by_person.sort_by { |pid, cells| [ -cells.values.sum { |c| c[:messages] + ROLES.sum { |r| c[r] } }, pid ] }
                          .first(@limit)
        persons = Person.where(id: ranked.map(&:first)).includes(:default_alias).index_by(&:id)
        Person.preload_public_visibility(persons.values)
        committers = ContributorMembership.where(person_id: persons.keys, contributor_type: "committer").pluck(:person_id).to_set
        list = ranked.filter_map do |pid, cells|
          next unless persons[pid]

          { person: persons[pid], committer: committers.include?(pid), cells: cells,
            total: cells.values.sum { |c| c[:messages] } }
        end
        list.sort_by { |r| [ r[:cells].keys.min, -r[:total], r[:person].id ] }
      end
    end

    def cycle_starts
      Cycles.named.to_h { |c| [ quarter_of(c.starts_at.utc), c.label ] }
    end

    private

    def topic_ids
      @topic_ids ||= FeatureGroupTopic.where(feature_group_id: @group.subtree_ids).joins(:topic)
                                      .merge(Topic.active).pluck(:topic_id)
    end

    def message_counts
      @message_counts ||= Message.where(topic_id: topic_ids).where.not(sender_person_id: nil)
                                 .group(:sender_person_id, Arel.sql(format(QUARTER_SQL, "messages.created_at"))).count
    end

    def role_counts
      @role_counts ||= CommitPerson.joins(:commit).where(role: ROLE_KEYS.keys, commits: { cherry_picked_from_sha: nil })
                                   .where.not(person_id: nil)
                                   .where(commit_id: CommitTopic.where(topic_id: topic_ids).select(:commit_id))
                                   .group(:person_id, :role, Arel.sql(format(QUARTER_SQL, "commits.committed_at"))).count
                                   .to_h { |(pid, role, q), n| [ [ pid, q, ROLE_KEYS[role] ], n ] }
    end

    def people_cells
      cells = {}
      message_counts.each do |(pid, q), n|
        (cells[pid] ||= {})[q] = { messages: n, committed: 0, authored: 0, reviewed: 0, role: nil }
      end
      role_counts.each do |(pid, q, role), n|
        ((cells[pid] ||= {})[q] ||= { messages: 0, committed: 0, authored: 0, reviewed: 0, role: nil })[role] = n
      end
      cells.each_value do |per_q|
        per_q.each_value { |c| c[:role] = ROLES.find { |r| c[r] > 0 } || :discussed }
      end
      cells
    end

    def quarter_of(time) = "#{time.year}-Q#{(time.month - 1) / 3 + 1}"

    def span(first, last)
      y, q = first.split("-Q").map(&:to_i)
      out = []
      loop do
        key = "#{y}-Q#{q}"
        out << key
        break if key == last || out.size > 400

        q += 1
        (q = 1; y += 1) if q > 4
      end
      out
    end
  end
end
