module FeatureStats
  class Dashboard
    Box = Data.define(:node, :children_count, :kind_messages, :total_messages, :feature_threads, :started, :commits, :open_bugs,
                      :open_high, :open_medium, :closed_bugs, :people_count, :top_people, :top_children,
                      :more_children, :direct, :sizes)

    Bubble = Data.define(:key, :name, :kind, :node, :topic_id, :metrics, :children)

    BUBBLE_METRICS = %i[messages threads people committers commits started].freeze
    TABS = %w[all committer_involved no_committer started committed].freeze
    SIZES = %w[major moderate minor].freeze
    PER_PAGE = 25
    TOP_PEOPLE = 8
    TOP_CHILDREN = 4
    NONE = :none

    GROUP_JOIN = <<~SQL.squish.freeze
      LEFT JOIN feature_group_topics fgt ON fgt.topic_id = %<topic>s
      LEFT JOIN feature_groups fg ON fg.id = fgt.feature_group_id AND fg.merged_into_id IS NULL
      LEFT JOIN feature_groups pa ON pa.id = fg.parent_id
    SQL
    GROUP_COLS = [
      "fg.id", Arel.sql(FeatureGroup.area_id_sql("fg")), Arel.sql("COALESCE(#{FeatureGroup.category_id_sql('fg')}, pa.parent_id)")
    ].freeze

    def initialize(cycle:, node: nil, user: nil)
      @cycle = cycle
      @node = node
      @user = user
      @visibility = Bugs::Visibility.new(user)
    end

    def kpis
      @kpis ||= begin
        rows = thread_rows
        people = person_rows
        bugs = bug_totals
        {
          feature_threads: rows.size,
          started: rows.count { |r| r[:started] },
          people: people.map { |r| r[:person_id] }.uniq.size,
          committers: people.select { |r| r[:committer] }.map { |r| r[:person_id] }.uniq.size,
          committer_replied: rows.count { |r| r[:committer_messages] > 0 },
          patch_no_committer: rows.count { |r| r[:patch_messages] > 0 && r[:committer_messages] == 0 },
          committed_threads: rows.count { |r| r[:commits] > 0 },
          commits: rows.sum { |r| r[:commits] },
          open_bugs: bugs[:open], open_high: bugs[:high], open_medium: bugs[:medium], closed_bugs: bugs[:closed]
        }
      end
    end

    def boxes
      @boxes ||= begin
        open_by = open_bug_rows.group_by { |r| box_key(r) }
        closed_by = closed_bug_rows.group_by { |r| box_key(r) }
        threads_by = thread_rows.group_by { |r| box_key(r) }
        people_by = person_rows.group_by { |r| thread_box[r[:topic_id]] }
        totals = all_kind_totals
        keys = (threads_by.keys + open_by.keys + closed_by.keys).uniq
        nodes = FeatureGroup.where(id: keys.grep(Integer)).index_by(&:id)
        children = child_nodes(nodes.values)

        list = keys.map do |key|
          node = nodes[key]
          trows = threads_by[key] || []
          opens = open_by[key] || []
          prows = people_by[key] || []
          top, more = node && node == @node ? [ [], 0 ] : top_children(node, trows, prows, children)
          Box.new(
            node: node, children_count: node == @node ? 0 : children[node&.id]&.size || 0,
            kind_messages: totals[key]&.fetch(:kinds) || {}, total_messages: totals[key]&.fetch(:messages) || 0,
            feature_threads: trows.size, started: trows.count { |r| r[:started] }, commits: trows.sum { |r| r[:commits] },
            open_bugs: opens.size, open_high: opens.count { |r| r[:impact] == "high" },
            open_medium: opens.count { |r| r[:impact] == "medium" },
            closed_bugs: (closed_by[key] || []).size,
            people_count: totals[key]&.fetch(:people) || 0,
            top_people: top_people(prows), top_children: top, more_children: more,
            direct: !node.nil? && !@node.nil? && node.id == @node.id,
            sizes: SIZES.index_with { |sz| trows.count { |r| r[:size] == sz } }.select { |_, n| n > 0 }
          )
        end
        list.sort_by { |b| [ b.node ? 0 : 1, -b.feature_threads, b.node&.name.to_s ] }
      end
    end

    def bubbles
      @bubbles ||= begin
        rows_by = thread_rows.group_by { |r| box_key(r) }
        ids = thread_rows.flat_map { |r| [ r[:gid], r[:aid] ] }.compact.uniq
        groups = FeatureGroup.where(id: ids).index_by(&:id)
        titles = Topic.where(id: thread_rows.map { |r| r[:topic_id] }).pluck(:id, :title).to_h
        boxes.filter_map do |box|
          node = box.node
          rows = rows_by[node ? node.id : NONE]
          next if rows.blank?

          kind = if node.nil? then "none"
          elsif box.direct && (node.category? || node.area?) then "direct"
          else node_kind(node)
          end
          Bubble.new(key: node ? "fg-#{node.id}" : "none", name: node&.name || "No area yet", kind: kind, node: node,
                     topic_id: nil, metrics: bubble_metrics(rows),
                     children: bubble_children(node, box.direct, rows, groups, titles))
        end
      end
    end

    def monthly
      @monthly ||= begin
        months = month_list
        series = boxes.select { |b| b.feature_threads > 0 }.map do |b|
          { name: b.node&.name || "No area yet", key: b.node&.id || NONE }
        end
        counts = Hash.new(0)
        month_counts.each do |topic_id, month, n|
          counts[[ thread_box[topic_id], month ]] += n
        end
        {
          months: months,
          series: series.map { |s| { name: s[:name], data: months.map { |m| counts[[ s[:key], m ]] } } }
        }
      end
    end

    def threads(tab:, page: 1, size: nil)
      ids = filtered(tab, size).map { |r| r[:topic_id] }
      FeatureThreadCycle.where(cycle: @cycle.key, topic_id: ids).includes(:topic)
                        .order(last_message_at: :desc, id: :desc).page(page).per(PER_PAGE)
    end

    def tab_counts(size: nil)
      TABS.index_with { |tab| filtered(tab, size).size }
    end

    def recent_changes(limit: 1000)
      scope = WikiEdit.where(domain: %w[classification tree])
      if @node
        topics = FeatureGroupTopic.where(feature_group_id: @node.subtree_ids).select(:topic_id)
        scope = WikiEdit.where(domain: "classification", topic_id: topics)
                        .or(WikiEdit.where(domain: "tree", feature_group_id: @node.subtree_ids))
      end
      scope.order(id: :desc).limit(limit)
    end

    private

    def node_kind(node)
      return "category" if node.category?

      node.area? ? "area" : "group"
    end

    def bubble_children(node, direct, rows, groups, titles)
      return [] unless node

      list = if node.category? && !direct
        rows.group_by { |r| r[:aid] }.filter_map { |id, rs| group_bubble(groups[id], rs) }
      elsif node.area? && !direct
        rows.group_by { |r| r[:gid] }.filter_map do |id, rs|
          next group_bubble(groups[id], rs) unless id == node.id

          Bubble.new(key: "direct-#{node.id}", name: "Placed directly", kind: "direct", node: node, topic_id: nil,
                     metrics: bubble_metrics(rs), children: [])
        end
      else
        rows.map do |r|
          Bubble.new(key: "topic-#{r[:topic_id]}", name: titles[r[:topic_id]].to_s, kind: "thread", node: nil,
                     topic_id: r[:topic_id], metrics: bubble_metrics([ r ]), children: [])
        end
      end
      list.sort_by { |b| [ -b.metrics[:messages], b.name ] }
    end

    def group_bubble(group, rows)
      return unless group

      Bubble.new(key: "fg-#{group.id}", name: group.name, kind: node_kind(group), node: group, topic_id: nil,
                 metrics: bubble_metrics(rows), children: [])
    end

    def bubble_metrics(rows)
      people = rows.flat_map { |r| people_by_topic[r[:topic_id]] || [] }
      {
        messages: rows.sum { |r| r[:messages] }, threads: rows.size,
        people: people.map { |p| p[:person_id] }.uniq.size,
        committers: people.select { |p| p[:committer] }.map { |p| p[:person_id] }.uniq.size,
        commits: rows.sum { |r| r[:commits] }, started: rows.count { |r| r[:started] }
      }
    end

    def people_by_topic
      @people_by_topic ||= person_rows.group_by { |r| r[:topic_id] }
    end

    def filtered(tab, size = nil)
      rows = size ? thread_rows.select { |r| r[:size] == size } : thread_rows
      case tab.to_s
      when "committer_involved"
        rows.select { |r| r[:committer_messages] > 0 && r[:patch_messages] > 0 && r[:commits] == 0 }
      when "no_committer"
        rows.select { |r| r[:patch_messages] > 0 && r[:committer_messages] == 0 }
      when "started" then rows.select { |r| r[:started] }
      when "committed" then rows.select { |r| r[:commits] > 0 }
      when "all" then rows
      else raise ArgumentError, "unknown tab #{tab}"
      end
    end

    def thread_rows
      @thread_rows ||= begin
        rel = FeatureThreadCycle.where(cycle: @cycle.key)
                                .joins("JOIN classification_states cs ON cs.topic_id = feature_thread_cycles.topic_id")
                                .where(cs: { kind: Classify::SIZED_KINDS })
                                .joins(format(GROUP_JOIN, topic: "feature_thread_cycles.topic_id"))
        rel = rel.where("fg.id IN (?)", @node.subtree_ids) if @node
        rel.pluck(:topic_id, "cs.kind", "cs.size", :messages, :committer_messages, :patch_messages, :commits,
                  :started_in_cycle, *GROUP_COLS).map do |tid, kind, size, msgs, cm, pm, commits, started, gid, aid, cid|
          { topic_id: tid, kind: kind, size: size, messages: msgs, committer_messages: cm, patch_messages: pm, commits: commits,
            started: started, gid: gid, aid: aid, cid: cid }
        end
      end
    end

    def all_kind_totals
      @all_kind_totals ||= begin
        rel = FeatureThreadCycle.where(cycle: @cycle.key)
                                .joins("JOIN classification_states cs ON cs.topic_id = feature_thread_cycles.topic_id")
                                .joins(format(GROUP_JOIN, topic: "feature_thread_cycles.topic_id"))
        rel = rel.where("fg.id IN (?)", @node.subtree_ids) if @node
        rows = rel.pluck(:topic_id, "cs.kind", :messages, *GROUP_COLS)
        keys = rows.to_h { |tid, _, _, g, a, c| [ tid, box_key({ gid: g, aid: a, cid: c }) ] }
        people = FeatureThreadCyclePerson.where(cycle: @cycle.key, topic_id: keys.keys).distinct.pluck(:topic_id, :person_id)
        out = Hash.new { |h, k| h[k] = { kinds: Hash.new(0), messages: 0, people: Set.new } }
        rows.each do |tid, kind, msgs, *|
          entry = out[keys[tid]]
          entry[:kinds][kind] += msgs
          entry[:messages] += msgs
        end
        people.each { |tid, pid| out[keys[tid]][:people] << pid }
        out.transform_values { |e| e.merge(people: e[:people].size, kinds: e[:kinds].to_h) }
      end
    end

    def person_rows
      @person_rows ||= begin
        ids = thread_rows.map { |r| r[:topic_id] }
        FeatureThreadCyclePerson.where(cycle: @cycle.key, topic_id: ids)
                                .pluck(:topic_id, :person_id, :messages, :committer)
                                .map { |t, p, m, c| { topic_id: t, person_id: p, messages: m, committer: c } }
      end
    end

    def bug_scope
      rel = BugThread.joins(format(GROUP_JOIN, topic: "bug_threads.topic_id"))
      @node ? rel.where("fg.id IN (?)", @node.subtree_ids) : rel
    end

    def open_bug_rows
      @open_bug_rows ||= begin
        rel = bug_scope.joins("JOIN bug_states bs ON bs.topic_id = bug_threads.topic_id")
                       .where(fixed_at: nil).where(reported_at: reported_range)
                       .where(bs: { verdict: "confirmed_bug" })
                       .where.not(topic_id: ClassificationState.hiding_bugs.select(:topic_id))
        rel = rel.where(topic_id: @visibility.states.select(:topic_id)) unless @visibility.admin?
        rel.pluck("bs.impact", *GROUP_COLS).map { |imp, g, a, c| { impact: imp, gid: g, aid: a, cid: c } }
      end
    end

    def closed_bug_rows
      @closed_bug_rows ||= begin
        rel = bug_scope.where(fixed_at: reported_range)
                       .where.not(topic_id: ClassificationState.hiding_bugs.select(:topic_id))
        unless @visibility.admin?
          hidden = BugState.where.not(topic_id: @visibility.states.select(:topic_id)).select(:topic_id)
          rel = rel.where.not(topic_id: hidden).where.not(topic_id: TriageHold.active.select(:topic_id))
        end
        rel.pluck(*GROUP_COLS).map { |g, a, c| { gid: g, aid: a, cid: c } }
      end
    end

    def reported_range
      @cycle.ends_at ? (@cycle.starts_at...@cycle.ends_at) : (@cycle.starts_at..)
    end

    def bug_totals
      {
        open: open_bug_rows.size,
        high: open_bug_rows.count { |r| r[:impact] == "high" },
        medium: open_bug_rows.count { |r| r[:impact] == "medium" },
        closed: closed_bug_rows.size
      }
    end

    def box_key(row)
      gid, aid, cid = row.values_at(:gid, :aid, :cid)
      if @node.nil?
        gid.nil? || aid.nil? ? NONE : (cid || aid)
      elsif @node.category?
        aid || @node.id
      else
        gid
      end
    end

    def thread_box
      @thread_box ||= thread_rows.to_h { |r| [ r[:topic_id], box_key(r) ] }
    end

    def child_nodes(nodes)
      areas = nodes.select { |n| n.category? }.map(&:id)
      groups = nodes.select { |n| n.area? }.map(&:id)
      live = FeatureGroup.live.where(parent_id: areas + groups).group_by(&:parent_id)
      live.transform_values { |list| list.sort_by(&:name) }
    end

    def child_key(node, row)
      if node.category?
        row[:aid]
      elsif node.area? && row[:gid] != node.id
        row[:gid]
      end
    end

    def top_children(node, trows, prows, children)
      return [ [], 0 ] unless node && (node.category? || node.area?)

      grouped = trows.group_by { |r| child_key(node, r) }.except(nil)
      committers = prows.select { |r| r[:committer] }.group_by { |r| thread_child[[ node.id, r[:topic_id] ]] }
      nodes = FeatureGroup.where(id: grouped.keys).index_by(&:id)
      list = grouped.filter_map do |id, rs|
        next unless (n = nodes[id])

        [ n, rs.size, rs.sum { |r| r[:messages] }, (committers[id] || []).map { |r| r[:person_id] }.uniq.size ]
      end.sort_by { |c| [ -c[1], -c[2], c[0].name ] }
      [ list.first(TOP_CHILDREN), [ (children[node.id]&.size || 0) - [ list.size, TOP_CHILDREN ].min, 0 ].max ]
    end

    def thread_child
      @thread_child ||= thread_rows.each_with_object({}) do |r, h|
        h[[ r[:aid], r[:topic_id] ]] = r[:gid]
        h[[ r[:cid], r[:topic_id] ]] = r[:aid]
      end
    end

    def top_people(prows)
      sums = prows.group_by { |r| r[:person_id] }.map do |pid, rs|
        [ pid, rs.any? { |r| r[:committer] }, rs.sum { |r| r[:messages] } ]
      end.sort_by { |pid, _, m| [ -m, pid ] }.first(TOP_PEOPLE)
      people = Person.where(id: sums.map(&:first)).index_by(&:id)
      sums.filter_map { |pid, c, m| [ people[pid], c, m ] if people[pid] }
    end

    def month_list
      first = @cycle.starts_at.utc.to_date.beginning_of_month
      last = ((@cycle.ends_at || Time.current).utc - 1.second).to_date.beginning_of_month
      months = []
      (months << first.strftime("%Y-%m"); first = first.next_month) while first <= last
      months
    end

    def month_counts
      ids = thread_rows.map { |r| r[:topic_id] }
      return [] if ids.empty?

      Message.where(topic_id: ids, created_at: reported_range)
             .group(:topic_id, Arel.sql("to_char(messages.created_at, 'YYYY-MM')")).count
             .map { |(t, m), n| [ t, m, n ] }
    end
  end
end
