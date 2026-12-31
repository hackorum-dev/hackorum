module AgenticReviews
  class ThreadReviews
    CardReview = Data.define(:review, :findings, :newly_fixed)
    CardFinding = Data.define(:fid, :category, :color, :text, :url, :since, :first_seen)
    ReviewerHistory = Data.define(:reviewer, :reviews_by_version, :rows)
    FidRow = Data.define(:fid, :category, :color, :text, :cells, :status, :status_version)

    # Open fids (fid => version their open run started) and the newly fixed count, as of one reviewed version
    Snapshot = Data.define(:run_starts, :newly_fixed)
    Track = Data.define(:rows, :snapshots, :first_seen)

    def initialize(topic)
      @topic = topic
    end

    def patchsets
      @patchsets ||= Patchsets.versions([ @topic.id ])[@topic.id] || []
    end

    def version_of(message_id)
      @version_index ||= patchsets.to_h { |p| [ p.message_id, p.version ] }
      @version_index[message_id]
    end

    def reviews
      @reviews ||= begin
        rows = AgenticReview.visible
                            .joins(:message)
                            .where(messages: { topic_id: @topic.id, is_patch_submission: true })
                            .eager_load(TopicSummaries::REVIEWER_PRELOAD)
                            .preload(:findings)
                            .order(:reviewed_at, :id)
                            .to_a
        Person.preload_safe_public_names(rows.filter_map { |r| r.agentic_reviewer&.user&.person })
        rows
      end
    end

    def by_message
      @by_message ||= reviews.group_by(&:message_id)
                             .transform_values { |list| TopicSummaries.sort_by_reviewer(list) }
    end

    def summary
      return @summary if defined?(@summary)

      @summary = TopicSummaries.build(patchsets, by_message)
    end

    def card
      return @card if defined?(@card)
      return @card = nil unless summary

      @card = by_message.fetch(summary.message_id, []).map do |review|
        track = tracks[review.agentic_reviewer_id]
        snap = track.snapshots.fetch(summary.version)
        findings = review.findings.select { |f| f.status == "open" }.map do |f|
          CardFinding.new(fid: f.fid, category: f.category, color: f.color, text: f.text, url: f.url,
                          since: f.fid && snap.run_starts[f.fid],
                          first_seen: f.fid && track.first_seen[f.fid])
        end
        CardReview.new(review: review, findings: findings, newly_fixed: snap.newly_fixed)
      end
    end

    def history
      @history ||= reviews_by_reviewer.map do |reviewer_id, by_version|
        ReviewerHistory.new(reviewer: by_version.values.first.agentic_reviewer,
                            reviews_by_version: by_version,
                            rows: tracks[reviewer_id].rows)
      end.sort_by do |h|
        [ -h.reviews_by_version.values.map(&:reviewed_at).max.to_f, h.reviewer.name.downcase ]
      end
    end

    private

    # reviewer_id => {version => review}, versions ascending
    def reviews_by_reviewer
      @reviews_by_reviewer ||= reviews.each_with_object({}) do |review, out|
        version = version_of(review.message_id)
        (out[review.agentic_reviewer_id] ||= {})[version] = review if version
      end.transform_values { |h| h.sort.to_h }
    end

    def tracks
      @tracks ||= reviews_by_reviewer.transform_values { |by_version| track(by_version) }
    end

    def track(by_version)
      latest = patchsets.size
      fids = {}
      snapshots = {}

      (1..latest).each do |v|
        review = by_version[v]
        unless review
          fids.each_value { |s| s[:cells][v] = :gap if s[:state] == :open }
          next
        end

        newly_fixed = 0
        review.findings.each do |f|
          next unless f.fid

          s = fids[f.fid] ||= { cells: {}, state: nil, first_seen: v }
          s[:last] = f
          status = f.status.to_sym
          if status == :open
            s[:cells][v] = [ :open, f.color ]
            s[:run_start] = v unless s[:state] == :open
          elsif s[:state].nil? || s[:state] == :open
            newly_fixed += 1 if status == :fixed && s[:state] == :open
            s[:cells][v] = status
            s[:closed_at] = v
          else
            next
          end
          s[:state] = status
        end
        run_starts = fids.filter_map { |fid, s| [ fid, s[:run_start] ] if s[:state] == :open }.to_h
        snapshots[v] = Snapshot.new(run_starts: run_starts, newly_fixed: newly_fixed)
      end

      rows = fids.map do |fid, s|
        FidRow.new(fid: fid, category: s[:last].category, color: s[:last].color, text: s[:last].text,
                   cells: (1..latest).to_h { |v| [ v, s[:cells][v] ] },
                   status: s[:state],
                   status_version: s[:state] == :open ? s[:run_start] : s[:closed_at])
      end
      Track.new(rows: rows.sort_by { |r| [ r.status == :open ? 0 : 1, r.fid ] }, snapshots: snapshots,
                first_seen: fids.transform_values { |s| s[:first_seen] })
    end
  end
end
