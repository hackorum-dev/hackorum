module Api
  module V1
    class AgenticReviewSerializer < BaseSerializer
      def brief
        topic_id = record.message.topic_id
        patchsets = AgenticReviews::Patchsets.versions([ topic_id ]).fetch(topic_id, [])
        version = patchsets.find { |patchset| patchset.message_id == record.message_id }&.version
        {
          id: record.id,
          topic_id: topic_id,
          patchset_version: version,
          latest: version.present? && version == patchsets.size,
          color: record.color,
          reviewed_at: record.reviewed_at,
          submitted_at: record.submitted_at,
          edited_at: record.edited_at,
          url: site_url(routes.topic_path(topic_id))
        }
      end

      def full
        {
          **brief,
          review_url: record.url,
          hidden: record.hidden_at.present?,
          verdict: record.verdict,
          verdict_color: record.verdict_color,
          counts: Array(record.counts).to_h { |row| [ row["category"], row["count"] ] },
          findings: record.findings.map do |finding|
            { id: finding.fid, category: finding.category, text: finding.text, url: finding.url, status: finding.status }
          end
        }
      end
    end
  end
end
