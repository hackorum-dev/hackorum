module Bugs
  module ThreadFacts
    ROWS = <<~SQL.squish.freeze
      SELECT t.id AS topic_id,
             t.created_at AS reported_at,
             EXISTS (SELECT 1 FROM messages m
                     WHERE m.topic_id = t.id AND m.sender_person_id IS DISTINCT FROM t.creator_person_id) AS has_replies,
             EXISTS (SELECT 1 FROM messages m JOIN attachments a ON a.message_id = m.id
                     WHERE m.topic_id = t.id AND (a.file_name ILIKE '%.patch' OR a.file_name ILIKE '%.diff')) AS has_patch,
             EXISTS (SELECT 1 FROM commitfest_patch_topics cpt WHERE cpt.topic_id = t.id) AS in_commitfest,
             LEAST(
               (SELECT MIN(c.committed_at) FROM commit_topics ct JOIN commits c ON c.id = ct.commit_id
                WHERE ct.topic_id = t.id),
               (SELECT MIN(c.committed_at) FROM triage_commits tc JOIN commits c ON c.id = tc.commit_id
                WHERE tc.triage_run_id = bs.triage_run_id AND tc.role = 'fix')
             ) AS fixed_at,
             :now AS refreshed_at
      FROM topics t
      LEFT JOIN bug_states bs ON bs.topic_id = t.id
      WHERE t.merged_into_topic_id IS NULL
        AND (bs.id IS NOT NULL
             OR (t.created_at >= :since
                 AND EXISTS (SELECT 1 FROM (SELECT DISTINCT ON (topic_id) topic_id, kind, not_a_bug
                                            FROM classification_runs
                                            WHERE status = 'done' AND topic_id = t.id
                                            ORDER BY topic_id, created_at DESC, id DESC) cr
                             WHERE cr.kind = 'bug' AND cr.not_a_bug IS NOT TRUE)))
    SQL

    module_function

    def rebuild!
      now = Time.current
      sql = ApplicationRecord.sanitize_sql_array([ ROWS, { now: now, since: Bugs::SINCE } ])
      BugThread.transaction do
        BugThread.connection.execute(<<~SQL.squish)
          INSERT INTO bug_threads (topic_id, reported_at, has_replies, has_patch, in_commitfest, fixed_at, refreshed_at)
          #{sql}
          ON CONFLICT (topic_id) DO UPDATE SET
            reported_at = EXCLUDED.reported_at, has_replies = EXCLUDED.has_replies,
            has_patch = EXCLUDED.has_patch, in_commitfest = EXCLUDED.in_commitfest,
            fixed_at = EXCLUDED.fixed_at, refreshed_at = EXCLUDED.refreshed_at
        SQL
        BugThread.where.not(refreshed_at: now).delete_all
      end
      BugThread.count
    end
  end
end
