module Stats
  class Period
    # The Pulse tab: one grouped query per series and phase window, summed into
    # the Phases buckets. "Committer" is decided per bucket: a person who had
    # committed anything by the end of it.
    class Pulse
      STRIPS = [
        { key: "commits", label: "Commits authored", unit: "commits", split: true },
        { key: "messages", label: "Messages", unit: "mails", split: true },
        { key: "new_threads", label: "New threads", unit: "threads", split: true },
        { key: "patch_submissions", label: "Patch submissions", unit: "mails with a patch", split: true },
        { key: "active_people", label: "Active people", unit: "people", split: true },
        { key: "first_time_posters", label: "First-time posters", unit: "people", split: false },
        { key: "threads_landing", label: "Threads landing their first commit", unit: "threads", split: false }
      ].freeze

      def initialize(period, gran:)
        @period = period
        @scopes = period.scopes
        @phases = Phases.new(period, gran: gran)
      end

      def to_h
        @phases.frame.merge(strips: STRIPS.map { |strip| strip.merge(send(strip[:key])) })
      end

      private

      def buckets = @phases.buckets

      def bucket_end(index)
        index + 1 < buckets.size ? buckets[index + 1][:start] : @period.end_at
      end

      def trunc_sql(column)
        Arel.sql("date_trunc('#{@phases.gran}', #{column})")
      end

      def committer_at?(person_id, index)
        first = person_id && @scopes.first_commit_at[person_id]
        return false if first.blank?

        index + 1 < buckets.size ? first < bucket_end(index) : first <= bucket_end(index)
      end

      # rows: [[time, person_id, count]] -> { committers: [], others: [] }
      def split_rows(rows)
        committers = Array.new(buckets.size, 0)
        others = Array.new(buckets.size, 0)
        rows.each do |time, person_id, count|
          index = @phases.index_of(time) or next
          (committer_at?(person_id, index) ? committers : others)[index] += count.to_i
        end
        { committers: committers, others: others }
      end

      # the phase rule applied per phase window
      def windowed(relation, time_column, thread_column)
        @phases.windows.map { |from, to, _| @scopes.in_phase(relation, time_column, thread_column, from, to) }
      end

      def messages_windows
        windowed(Message.all, :created_at, :topic_id)
      end

      # --- series ---------------------------------------------------------

      # one author per commit (Authorship#primary) so the strip adds up to
      # the commit count; an unresolved author counts as others
      def commits
        primary = @scopes.authorship.primary
        rows = @scopes.commits.pluck(:id, :committed_at).map { |id, at| [ at, primary[id], 1 ] }
        split_rows(rows)
      end

      def messages
        rows = messages_windows.flat_map do |rel|
          rel.group(trunc_sql("messages.created_at"), :sender_person_id)
             .pluck(trunc_sql("messages.created_at"), :sender_person_id, Arel.sql("COUNT(*)"))
        end
        split_rows(rows)
      end

      def new_threads
        rows = windowed(Topic.active, :created_at, :id).flat_map do |rel|
          rel.group(trunc_sql("topics.created_at"), :creator_person_id)
             .pluck(trunc_sql("topics.created_at"), :creator_person_id, Arel.sql("COUNT(*)"))
        end
        split_rows(rows)
      end

      def patch_submissions
        rows = messages_windows.flat_map do |rel|
          rel.where(is_patch_submission: true)
             .group(trunc_sql("messages.created_at"), :sender_person_id)
             .pluck(trunc_sql("messages.created_at"), :sender_person_id, Arel.sql("COUNT(*)"))
        end
        split_rows(rows)
      end

      # [[bucket_time, person_id]] of everyone who wrote in the bucket
      def active_rows
        @active_rows ||= messages_windows.flat_map do |rel|
          rel.distinct.pluck(trunc_sql("messages.created_at"), :sender_person_id)
        end.uniq
      end

      def active_people
        split_rows(active_rows.map { |time, person_id| [ time, person_id, 1 ] })
      end

      # among the bucket's active people, those whose first message ever is
      # in that bucket
      def first_time_posters
        ids = active_rows.map(&:last).uniq
        firsts = Message.where(sender_person_id: ids).group(:sender_person_id).minimum(:created_at)
        times = active_rows.filter_map do |time, person_id|
          first = firsts[person_id]
          time if first && @phases.truncate(first.in_time_zone) == time.in_time_zone
        end
        { values: @phases.fill(times) }
      end

      # first commit within this release's scope, not the thread's first ever
      def threads_landing
        rows = CommitTopic.where(commit_id: @scopes.commit_ids)
                          .joins(:commit).group(:topic_id).minimum("commits.committed_at")
        { values: @phases.fill(rows.values) }
      end
    end
  end
end
