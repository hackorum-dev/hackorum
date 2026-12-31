module FeatureStats
  class Page
    TABS = %w[all features bugs other].freeze
    SORTS = {
      "title" => "lower(topics.title)", "kind" => "cs.kind",
      "size" => "CASE cs.size WHEN 'major' THEN 0 WHEN 'moderate' THEN 1 WHEN 'minor' THEN 2 END", "cycle" => "topics.last_message_at",
      "messages" => "topics.message_count", "people" => "topics.participant_count",
      "state" => "topics.commit_count", "last" => "topics.last_message_at"
    }.freeze
    PER_PAGE = 25
    RELATED_LIMIT = 8
    WAITING_SPANS = [ [ "1m", 1.month ], [ "3m", 3.months ], [ "1y", 1.year ], [ "2y", 2.years ] ].freeze
    COMMITFEST_LATEST = <<~SQL.squish.freeze
      (SELECT cpc.status FROM commitfest_patch_topics cpt
         JOIN commitfest_patch_commitfests cpc ON cpc.commitfest_patch_id = cpt.commitfest_patch_id
         JOIN commitfests cf ON cf.id = cpc.commitfest_id
       WHERE cpt.topic_id = %s
       ORDER BY cf.start_date DESC, cf.id DESC LIMIT 1)
    SQL

    attr_reader :group, :cycle

    def initialize(group, user: nil, cycle: Cycles.current)
      @group = group
      @user = user
      @cycle = cycle || Cycles.last90
      @visibility = Bugs::Visibility.new(user)
    end

    def kpis
      @kpis ||= begin
        rows = thread_facts
        people = person_rows
        {
          feature_threads: rows.size,
          with_patch: rows.count { |r| r.patch_messages > 0 },
          started: rows.count(&:started_in_cycle),
          messages: rows.sum(&:messages),
          people: people.map(&:person_id).uniq.size,
          committers: committer_avatars(people),
          commitfest: commitfest_counts,
          commits: commit_scope.count,
          major: biggest_major,
          open_bugs: open_bug_states.count,
          closed_bugs: bug_counts.closed.count,
          other_bugs: bug_states.count - open_bug_states.count
        }
      end
    end

    def chips
      list = []
      list << { text: "Active in #{@cycle.label}", hot: true } if thread_facts.any?
      shipped = versions.select { |v| v.status == "shipped" }.map(&:major).sort
      list << { text: "Committed in #{shipped.map { |m| "PG#{m}" }.join(', ')}", hot: false } if shipped.any?
      first = Topic.where(id: topic_ids).minimum(:created_at)
      list << { text: "Worked on since #{first.year}", hot: false } if first
      list << { text: pluralize(topic_ids.size, "thread"), hot: false } if topic_ids.any?
      list << { text: pluralize(timeline.people_count, "person"), hot: false } if timeline.people_count.positive?
      list
    end

    WIP_SORTS = %w[people messages last size].freeze
    SIZE_RANK = { "major" => 0, "moderate" => 1, "minor" => 2 }.freeze

    def wip(sort: "people")
      sort = "people" unless WIP_SORTS.include?(sort)
      (@wip ||= build_wip).sort_by do |r|
        last = -(r[:last_message_at]&.to_f || 0)
        case sort
        when "messages" then [ -r[:messages], last ]
        when "last" then [ last ]
        when "size" then [ SIZE_RANK.fetch(r[:size], 3), -r[:people_count], last ]
        else [ -r[:people_count], last ]
        end
      end
    end

    private def build_wip
      begin
        by_topic = person_rows.group_by(&:topic_id)
        persons = Person.where(id: person_rows.map(&:person_id)).includes(:default_alias).index_by(&:id)
        Person.preload_public_visibility(persons.values)
        history = commitfest_history(thread_facts.map(&:topic_id))
        thread_facts.map do |f|
          ppl = (by_topic[f.topic_id] || []).sort_by { |r| [ -r.messages, r.person_id ] }
          {
            topic: f.topic, kind: f.cs_kind, size: f.cs_size, enhancement: f.cs_enh, started: f.started_in_cycle,
            people_count: f.people, messages: f.messages, patch_messages: f.patch_messages, commits: f.commits,
            committers: ppl.select(&:committer).filter_map { |r| persons[r.person_id] },
            commitfest_status: f.commitfest_status, commitfest_history: history[f.topic_id] || [],
            no_committer_reply: f.patch_messages > 0 && f.committer_messages == 0,
            last_message_at: f.last_message_at, first_message_at: f.first_message_at,
            people: ppl.filter_map { |r| [ persons[r.person_id], r.committer, r.messages ] if persons[r.person_id] }
          }
        end
      end
    end

    def open_bugs(all: false)
      states = (all ? bug_states : open_bug_states).includes(:topic, :thread_facts).to_a
      rows = states.map do |s|
        reported = s.thread_facts&.reported_at || s.topic.created_at
        { topic: s.topic, state: s, verdict: s.verdict, impact: s.impact, effect: s.effect,
          review_state: s.review_state, reported_at: reported, fixed: s.thread_facts&.fixed_at.present?,
          waiting: waiting_label(reported) }
      end
      rows.sort_by { |r| r[:reported_at] }
    end

    def versions
      @versions ||= @group.feature_group_versions.order(major: :desc).to_a
    end

    def version_topics
      @version_topics ||= Topic.active.where(id: versions.flat_map { |v| Array(v.topic_ids) }).index_by(&:id)
    end

    def timeline
      @timeline ||= Timeline.new(@group)
    end

    def tab_counts
      TABS.index_with { |tab| tab_scope(tab).count }
    end

    def threads(tab: "all", sort: "last", dir: "desc", page: 1)
      expr = SORTS[sort.to_s] || SORTS["last"]
      way = dir.to_s == "asc" ? "ASC" : "DESC"
      tab_scope(tab).reorder(Arel.sql("#{expr} #{way} NULLS LAST"), id: :desc).page(page).per(PER_PAGE)
    end

    def thread_details(topics)
      ids = topics.map(&:id)
      states = ClassificationState.where(topic_id: ids).index_by(&:topic_id)
      status = ids.to_h do |id|
        [ id, ApplicationRecord.connection.select_value(format(COMMITFEST_LATEST, Integer(id))) ]
      end
      ids.to_h { |id| [ id, { state: states[id], commitfest: status[id] } ] }
    end

    def related
      @related ||= linked_groups.first(RELATED_LIMIT).map { |g, n| [ g, "#{n} thread #{n == 1 ? 'link' : 'links'}" ] }
    end

    def area_peers
      @area_peers ||= begin
        nodes =
          if @group.area?
            @group.children.live.to_a
          elsif @group.parent&.area?
            @group.parent.children.live.where.not(id: @group.id).to_a
          else
            []
          end
        taken = related.map { |g, _| g.id }
        nodes = nodes.reject { |g| taken.include?(g.id) } unless @group.area?
        counts = activity_counts(nodes.map(&:id))
        nodes.map { |g| [ g, counts[g.id].to_i ] }.sort_by { |g, n| [ -n, g.name.downcase ] }
      end
    end

    def history(limit: 2000)
      ids = @group.subtree_ids
      scope = WikiEdit.where(domain: "tree", feature_group_id: ids)
                      .or(WikiEdit.where(domain: "classification", topic_id: topic_ids))
                      .or(WikiEdit.where(domain: "classification", kind: "group")
                                  .where("wiki_edits.diff->'feature_group_id'->>0 IN (:ids) OR wiki_edits.diff->'feature_group_id'->>1 IN (:ids)", ids: ids.map(&:to_s)))
      scope.order(id: :desc).limit(limit).includes(:user, :topic, :feature_group)
    end

    def topic_ids
      @topic_ids ||= FeatureGroupTopic.where(feature_group_id: @group.subtree_ids).joins(:topic)
                                      .merge(Topic.active).distinct.pluck(:topic_id)
    end

    private

    def pluralize(n, word) = "#{n} #{n == 1 ? word : word.pluralize}"

    def thread_facts
      @thread_facts ||= FeatureThreadCycle.where(cycle: @cycle.key, topic_id: topic_ids)
                                          .joins("JOIN classification_states cs ON cs.topic_id = feature_thread_cycles.topic_id")
                                          .where(cs: { kind: Classify::SIZED_KINDS })
                                          .select("feature_thread_cycles.*, cs.kind AS cs_kind, cs.size AS cs_size, cs.enhancement AS cs_enh")
                                          .includes(:topic).order(last_message_at: :desc, id: :desc).to_a
    end

    def person_rows
      @person_rows ||= FeatureThreadCyclePerson.where(cycle: @cycle.key, topic_id: thread_facts.map(&:topic_id)).to_a
    end

    def committer_avatars(people)
      sums = people.select(&:committer).group_by(&:person_id).transform_values { |rs| rs.sum(&:messages) }
      persons = Person.where(id: sums.keys).includes(:default_alias).index_by(&:id)
      Person.preload_public_visibility(persons.values)
      sums.sort_by { |pid, m| [ -m, pid ] }.filter_map { |pid, m| [ persons[pid], true, m ] if persons[pid] }
    end

    def commitfest_counts
      patch_ids = CommitfestPatchTopic.where(topic_id: topic_ids).distinct.pluck(:commitfest_patch_id)
      latest = CommitfestPatchCommitfest.joins(:commitfest).where(commitfest_patch_id: patch_ids)
                                        .order("commitfests.start_date DESC, commitfests.id DESC")
                                        .pluck(:commitfest_patch_id, :status).uniq(&:first).map(&:last)
      latest.select { |s| Topics::CommitfestSummary::OPEN_STATUSES.include?(s) }.tally
    end

    def commitfest_history(ids)
      return {} if ids.empty?

      rows = CommitfestPatchTopic.where(topic_id: ids)
                                 .joins("JOIN commitfest_patch_commitfests cpc ON cpc.commitfest_patch_id = commitfest_patch_topics.commitfest_patch_id")
                                 .joins("JOIN commitfests cf ON cf.id = cpc.commitfest_id")
                                 .order("cf.start_date DESC, cf.id DESC")
                                 .pluck(:topic_id, "cf.name", "cpc.status")
      rows.group_by(&:first).transform_values { |rs| rs.map { |_, name, status| [ name, status ] }.uniq }
    end

    def commit_scope
      Commit.where(cherry_picked_from_sha: nil).where(id: CommitTopic.where(topic_id: topic_ids).select(:commit_id))
    end

    def biggest_major
      v = versions.select { |x| x.details.to_h["changes"].to_i.positive? }.max_by { |x| x.details["changes"].to_i }
      return unless v

      d = v.details
      { major: v.major, changes: d["changes"].to_i, lines_added: d["lines_added"], lines_removed: d["lines_removed"] }
    end

    def bug_states
      @visibility.states.where(topic_id: topic_ids)
    end

    def bug_counts = @bug_counts ||= Bugs::Counts.new(@visibility, topics: topic_ids)

    def open_bug_states = bug_counts.open

    def waiting_label(reported)
      age = Time.current - reported
      key = WAITING_SPANS.find { |_, span| age < span }&.first || "older"
      Bugs::Dashboard::WAITING_LABELS[key]
    end

    def tab_scope(tab)
      rel = Topic.active.where(id: topic_ids).joins("LEFT JOIN classification_states cs ON cs.topic_id = topics.id")
      case tab.to_s
      when "features" then rel.where(cs: { kind: Classify::SIZED_KINDS })
      when "bugs" then rel.where(cs: { kind: "bug" })
      when "other" then rel.where("cs.kind IS NULL OR cs.kind NOT IN (?)", Classify::SIZED_KINDS + [ "bug" ])
      else rel
      end
    end

    def activity_counts(ids)
      return {} if ids.empty?

      FeatureThreadCycle.where(cycle: @cycle.key)
                        .joins("JOIN feature_group_topics fgt ON fgt.topic_id = feature_thread_cycles.topic_id")
                        .joins("JOIN classification_states cs ON cs.topic_id = feature_thread_cycles.topic_id")
                        .joins("JOIN topics t ON t.id = feature_thread_cycles.topic_id")
                        .where(cs: { kind: Classify::SIZED_KINDS }, fgt: { feature_group_id: ids })
                        .where(t: { merged_into_topic_id: nil }).group("fgt.feature_group_id").count
    end

    def ancestor_ids
      [ @group.parent_id, @group.parent&.parent_id ].compact
    end

    def linked_groups
      other_ids = TopicLink.where(topic_id: topic_ids).where.not(other_topic_id: topic_ids).pluck(:other_topic_id)
      return [] if other_ids.empty?

      ids = FeatureGroupTopic.where(topic_id: other_ids).group(:feature_group_id).order(Arel.sql("COUNT(*) DESC")).count
      groups = FeatureGroup.live.where(id: ids.keys).where.not(id: @group.subtree_ids + ancestor_ids).index_by(&:id)
      ids.filter_map { |id, n| [ groups[id], n ] if groups[id] }
    end
  end
end
