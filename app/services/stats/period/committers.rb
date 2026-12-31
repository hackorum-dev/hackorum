module Stats
  class Period
    # The committers of one period side by side. Everything is per committer
    # over the scope commits they committed; "for others" is someone else's
    # patch by the authorship rule (CommitterReviewer#others_commit_ids).
    class Committers
      TOP_CHART = 12
      OTHER = "other committers".freeze

      def initialize(period)
        @period = period
        @scopes = period.scopes
        @phases = Phases.new(period, gran: "month")
      end

      def to_h
        rows = build_rows
        { llm: @scopes.llm?, rows: rows, change: change_chart(rows), lines_chart: lines_chart(rows), reviews_chart: reviews_chart(rows),
          monthly: monthly(rows) }
      end

      private

      # commit_id -> committer person_id over the scope
      def committer_of
        @committer_of ||= CommitPerson.parsed.where(commit_id: @scopes.commit_ids, role: CommitPerson::COMMITTER).where.not(person_id: nil)
                                      .pluck(:commit_id, :person_id).to_h
      end

      def commits_of
        @commits_of ||= committer_of.group_by(&:last).transform_values { |pairs| pairs.map(&:first) }
      end

      # commit_id -> [resolved author person ids]
      def authors_of
        @authors_of ||= CommitPerson.credited.where(commit_id: committer_of.keys, role: %w[author co_author]).where.not(person_id: nil)
                                    .order(:id).pluck(:commit_id, :person_id).group_by(&:first).transform_values { |p| p.map(&:last).uniq }
      end

      def metrics_for(ids)
        @metrics ||= {}
        @metrics[ids] ||= Metrics.new(@scopes, ids)
      end

      def window = @period.start...@period.end_at

      def thread_ids
        @thread_ids ||= @scopes.threads.pluck(:id)
      end

      # [[sender_person_id, topic_id, created_at]] of committers in release threads, in cycle
      def thread_messages
        @thread_messages ||= Message.where(topic_id: thread_ids, sender_person_id: commits_of.keys, created_at: window)
                                    .pluck(:sender_person_id, :topic_id, :created_at)
      end

      def build_rows
        people = ::Person.includes(:default_alias).where(id: commits_of.keys).index_by(&:id)
        ::Person.preload_public_visibility(people.values)
        by_sender = thread_messages.group_by(&:first)
        msg_counts = by_sender.transform_values(&:size)
        thread_counts = by_sender.transform_values { |rows| rows.map { |r| r[1] }.uniq.size }
        partners = @scopes.reply_partners(commits_of.keys)
        backported = @scopes.backported_keys.to_set
        keys = Commit.where(id: committer_of.keys).pluck(:id, Arel.sql("COALESCE(cherry_picked_from_sha, sha)")).to_h
        reviewed = reviewed_for_others
        since = @scopes.committer_since
        commits_of.map do |pid, ids|
          m = metrics_for(ids)
          by_others = m.by_others_ids
          added, removed = m.lines
          judged = m.judged_ids.to_set
          { id: pid, name: people[pid].display_name, email: people[pid].public_email, since: since[pid],
            commits: ids.size, own: ids.size - by_others.size, for_others: by_others.size,
            authors: by_others.flat_map { |id| authors_of.fetch(id, []) }.uniq.size,
            reverts: m.reverts, lines: added + removed, reviewed_for_others: reviewed.fetch(pid, 0),
            judged: judged.size, as_posted: m.verdict_rows.count { |r| judged.include?(r.scope_commit_id) && r.verdict == "as_is" },
            alone: m.alone_ids.size, messages: msg_counts.fetch(pid, 0), threads: thread_counts.fetch(pid, 0),
            people: partners.fetch(pid, []).size, backported: ids.count { |id| backported.include?(keys[id]) } }
        end.sort_by { |r| [ -r[:commits], r[:name] ] }
      end

      # reviewer credits on scope commits the person did not commit
      def reviewed_for_others
        CommitPerson.credited.where(commit_id: committer_of.keys, role: "reviewer").where.not(person_id: nil)
                    .pluck(:commit_id, :person_id)
                    .reject { |cid, pid| committer_of[cid] == pid }
                    .group_by(&:last).transform_values { |p| p.map(&:first).uniq.size }
      end

      def pct(part, whole) = whole.zero? ? 0 : (part * 100.0 / whole).round

      # every committer with an assessed commit: the table has no column for
      # the split, so nobody is folded away
      def change_chart(rows)
        top = rows.select { |r| r[:judged].positive? }
        levels = top.map do |r|
          m = metrics_for(commits_of[r[:id]])
          judged = m.judged_ids.to_set
          mine = m.verdict_rows.select { |v| judged.include?(v.scope_commit_id) }
          lv = mine.select { |v| v.verdict == "modified" }.map(&:change_level).tally
          parts = [ r[:as_posted], mine.count { |v| v.verdict == "partial" }, lv.fetch("light", 0), lv.fetch("moderate", 0), lv.fetch("significant", 0) ]
          [ r[:judged], *parts ]
        end
        labels = [ "as posted", "split from a series", "light", "moderate", "significant", "from discussion" ]
        { categories: top.map { |r| r[:name] },
          series: labels.each_with_index.map do |label, i|
            values = levels.map do |j, *parts|
              shown = parts.map { |n| pct(n, j) }
              i < parts.size ? shown[i] : (j.zero? ? 0 : [ 100 - shown.sum, 0 ].max)
            end
            { label: label, values: values, gray: label == "from discussion" }
          end }
      end

      def lines_chart(rows)
        top = rows.first(TOP_CHART)
        own, others = top.map do |r|
          ids = commits_of[r[:id]]
          m = metrics_for(ids)
          by_others = m.by_others_ids
          a, b = Metrics.new(@scopes, ids - by_others).lines
          c, d = Metrics.new(@scopes, by_others).lines
          [ a + b, c + d ]
        end.transpose.presence || [ [], [] ]
        { categories: top.map { |r| r[:name] }, series: [ { label: "own commits", values: own }, { label: "commits for others", values: others } ] }
      end

      def reviews_chart(rows)
        top = rows.sort_by { |r| [ -r[:reviewed_for_others], r[:name] ] }.first(TOP_CHART)
        { categories: top.map { |r| r[:name] }, series: [ { label: "reviews credited on other committers' commits", values: top.map { |r| r[:reviewed_for_others] } } ] }
      end

      # each series ranks and picks its own top committers
      def monthly(rows)
        names = rows.to_h { |r| [ r[:id], r[:name] ] }
        series = ->(pairs) { @phases.ranked_series(pairs, top: TOP_CHART, other: OTHER, name: ->(id) { names[id] }) }
        times = Commit.where(id: committer_of.keys).pluck(:id, :committed_at).to_h
        committed = committer_of.map { |cid, pid| [ times[cid], pid ] }
        authored = committer_of.map { |cid, _| [ times[cid], @scopes.authorship.primary[cid] ] }.select { |_, pid| commits_of.key?(pid) }
        reviewed = CommitPerson.credited.where(commit_id: committer_of.keys, role: "reviewer", person_id: commits_of.keys)
                               .pluck(:commit_id, :person_id).reject { |cid, pid| committer_of[cid] == pid }.map { |cid, pid| [ times[cid], pid ] }
        # release-thread messages only, no Pulse phase rule
        messages = thread_messages.map { |pid, _, at| [ at, pid ] }
        { buckets: @phases.buckets.map { |b| b[:label] }, windows: @phases.windows_h,
          commits: series.call(committed), authored: series.call(authored), reviewed: series.call(reviewed), messages: series.call(messages) }
      end
    end
  end
end
