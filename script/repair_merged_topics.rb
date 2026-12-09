#!/usr/bin/env ruby
# frozen_string_literal: true

# Rows left on merged topics: written after the merge by a racing writer
# (ingest, notes from an open page, classify results), or never cleaned up
# (participants and counts of the source).
#
# Moves messages, notes and feature group memberships to the final topic,
# rebuilds participants and counts of both sides, and reports every other
# table that still points at a merged topic.
#
# Usage:
#   ruby script/repair_merged_topics.rb           # dry run, report only
#   ruby script/repair_merged_topics.rb --apply   # move and rebuild

require_relative "../config/environment"

apply = ARGV.include?("--apply")

# by design: audit trail, copied list memberships, chains followed by final_topic,
# classification history
EXPECTED = %w[topic_merges.source_topic_id topic_merges.target_topic_id topic_mailing_lists.topic_id
              topics.merged_into_topic_id classification_runs.topic_id].freeze
HANDLED = %w[messages.topic_id notes.topic_id feature_group_topics.topic_id topic_participants.topic_id].freeze

conn = ActiveRecord::Base.connection
fk_columns = conn.select_rows(<<~SQL)
  SELECT c.conrelid::regclass::text, a.attname
  FROM pg_constraint c
  JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
  WHERE c.contype = 'f' AND c.confrelid = 'topics'::regclass
  ORDER BY 1, 2
SQL

puts "(dry run - use --apply to change anything)" unless apply
puts "Rows pointing at merged topics:"
fk_columns.each do |table, column|
  n = conn.select_value(<<~SQL)
    SELECT count(*) FROM #{conn.quote_table_name(table)} x
    JOIN topics t ON t.id = x.#{conn.quote_column_name(column)} WHERE t.merged_into_topic_id IS NOT NULL
  SQL
  next if n.zero?

  key = "#{table}.#{column}"
  tag = if EXPECTED.include?(key) then "expected"
  elsif HANDLED.include?(key) then "repaired by --apply"
  else "NOT HANDLED, look at these"
  end
  puts format("  %-45s %8d  %s", key, n, tag)
end

merged = Topic.merged
stale_ids = merged.where("message_count > 0 OR participant_count > 0 OR last_message_id IS NOT NULL")
                  .or(merged.where(id: TopicParticipant.select(:topic_id))).pluck(:id)
leftover_ids = (Message.where(topic_id: merged.select(:id)).distinct.pluck(:topic_id) +
                Note.where(topic_id: merged.select(:id)).distinct.pluck(:topic_id) +
                FeatureGroupTopic.where(topic_id: merged.select(:id)).pluck(:topic_id)).uniq

puts "#{stale_ids.size} merged topics with stale participants or counts"
puts "#{leftover_ids.size} merged topics with messages, notes or memberships to move"
exit 0 unless apply

finals = Set.new
leftover_ids.each do |id|
  source = Topic.find(id)
  final = source.final_topic
  next puts "  topic #{id}: merge chain loops, skipped" if final.merged?

  Topic.transaction do
    moved = Message.where(topic_id: id).update_all(topic_id: final.id)
    notes = Note.where(topic_id: id).update_all(topic_id: final.id)
    membership = FeatureGroupTopic.find_by(topic_id: id)
    if membership
      kept = FeatureGroupTopic.find_by(topic_id: final.id)
      kept ? membership.destroy! : membership.update!(topic_id: final.id)
      FeatureGroups::Versions.refresh_isolated!([ membership.feature_group_id, kept&.feature_group_id ].compact)
    end
    puts "  topic #{id} -> #{final.id}: #{moved} messages, #{notes} notes#{", membership #{kept ? 'dropped' : 'moved'}" if membership}"
  end
  finals << final.id
  stale_ids << id
end

finals.each { |id| Topic.find(id).recalculate_participants! }
stale_ids.uniq.each { |id| Topic.find(id).recalculate_participants! }
puts "Rebuilt #{finals.size} final and #{stale_ids.uniq.size} merged topics"
