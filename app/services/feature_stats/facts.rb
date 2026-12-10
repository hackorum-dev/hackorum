module FeatureStats
  module Facts
    CONDITION = "m.created_at >= :from AND (CAST(:to AS timestamp) IS NULL OR m.created_at < :to)"

    PEOPLE = <<~SQL.squish.freeze
      SELECT m.topic_id, :cycle AS cycle, m.sender_person_id AS person_id, COUNT(*) AS messages,
             EXISTS (SELECT 1 FROM contributor_memberships cm
                     WHERE cm.person_id = m.sender_person_id AND cm.contributor_type = 'committer') AS committer
      FROM messages m JOIN topics t ON t.id = m.topic_id
      WHERE t.merged_into_topic_id IS NULL AND #{CONDITION}
      GROUP BY m.topic_id, m.sender_person_id
    SQL

    THREADS = <<~SQL.squish.freeze
      SELECT p.topic_id, :cycle AS cycle, SUM(p.messages) AS messages, COUNT(*) AS people,
             COALESCE(SUM(p.messages) FILTER (WHERE p.committer), 0) AS committer_messages,
             (SELECT COUNT(*) FROM messages m
              WHERE m.topic_id = p.topic_id AND m.is_patch_submission AND #{CONDITION}) AS patch_messages,
             (SELECT COUNT(DISTINCT c.id) FROM commit_topics ct JOIN commits c ON c.id = ct.commit_id
              WHERE ct.topic_id = p.topic_id AND c.cherry_picked_from_sha IS NULL
                AND c.committed_at >= :from AND (CAST(:to AS timestamp) IS NULL OR c.committed_at < :to)) AS commits,
             t.created_at >= :from AND (CAST(:to AS timestamp) IS NULL OR t.created_at < :to) AS started_in_cycle,
             (SELECT MIN(m.created_at) FROM messages m WHERE m.topic_id = p.topic_id AND #{CONDITION}) AS first_message_at,
             (SELECT MAX(m.created_at) FROM messages m WHERE m.topic_id = p.topic_id AND #{CONDITION}) AS last_message_at,
             (SELECT cpc.status FROM commitfest_patch_topics cpt
                JOIN commitfest_patch_commitfests cpc ON cpc.commitfest_patch_id = cpt.commitfest_patch_id
                JOIN commitfests cf ON cf.id = cpc.commitfest_id
              WHERE cpt.topic_id = p.topic_id
              ORDER BY cf.start_date DESC, cf.id DESC LIMIT 1) AS commitfest_status,
             :now AS refreshed_at
      FROM feature_thread_cycle_people p JOIN topics t ON t.id = p.topic_id
      WHERE p.cycle = :cycle
      GROUP BY p.topic_id, t.created_at
    SQL

    module_function

    def rebuild!(cycle)
      cycle = Cycles.find(cycle) if cycle.is_a?(String)
      binds = { cycle: cycle.key, from: cycle.starts_at, to: cycle.ends_at, now: Time.current }
      conn = FeatureThreadCycle.connection
      FeatureThreadCycle.transaction do
        conn.execute(ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtext(?))", "feature_facts:#{cycle.key}" ]))
        FeatureThreadCycle.where(cycle: cycle.key).delete_all
        FeatureThreadCyclePerson.where(cycle: cycle.key).delete_all
        conn.execute(<<~SQL.squish)
          INSERT INTO feature_thread_cycle_people (topic_id, cycle, person_id, messages, committer)
          #{ApplicationRecord.sanitize_sql_array([ PEOPLE, binds ])}
        SQL
        conn.execute(<<~SQL.squish)
          INSERT INTO feature_thread_cycles (topic_id, cycle, messages, people, committer_messages, patch_messages,
                                             commits, started_in_cycle, first_message_at, last_message_at,
                                             commitfest_status, refreshed_at)
          #{ApplicationRecord.sanitize_sql_array([ THREADS, binds ])}
        SQL
      end
      FeatureThreadCycle.where(cycle: cycle.key).count
    end
  end
end
