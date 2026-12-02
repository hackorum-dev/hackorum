#!/usr/bin/env ruby
# frozen_string_literal: true

# Requeue lineage runs that never looked for a commit but should have: threads
# from before Lineage::Queue::CUTOFF (they go to full mode now) and threads
# whose story says a patch landed (lineage mode searches for those now). The
# old run stays; the topic goes back into its phase until a newer run exists.
#
# Prints what it would do and writes nothing unless --commit is given.
require_relative "../config/environment"

commit = ARGV.include?("--commit")

picked = Lineage::MissedCommitReruns.candidates
firsts = Message.where(topic_id: picked.map { |run, _| run.topic_id }, is_patch_submission: true)
                .group(:topic_id).minimum(:created_at)

picked.group_by(&:last).each do |reason, rows|
  years = rows.map { |run, _| firsts[run.topic_id]&.year }.tally.sort_by { |y, _| y.to_i }
  puts "#{reason}: #{rows.size} runs (#{years.map { |y, n| "#{y}:#{n}" }.join(' ')})"
end
picked.select { |_, reason| reason == "landed" }.each do |run, _|
  line = run.story.to_s.lines.find { |l| l.match?(Lineage::MissedCommitReruns::LANDED_RE) }
  puts "  run #{run.id} topic #{run.topic_id}: #{line.to_s.squish[0, 160]}"
end

unless commit
  puts "dry run, nothing written - pass --commit to apply"
  exit
end

puts "requested #{Lineage::MissedCommitReruns.request!(picked.map(&:first))} reruns"
%w[full lineage].each do |phase|
  puts "#{phase} queue now: #{Lineage::Queue.phase_scope(phase).unscope(:order).count}"
end
