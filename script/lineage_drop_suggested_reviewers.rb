# usage: bin/rails runner script/lineage_drop_suggested_reviewers.rb [--apply]
drop = Lineage::SuggestedReviewersDrop.new
plan = drop.plan
puts "verdicts #{plan[:verdicts]} (suggestions #{plan[:entries]}), llm reviewer credits #{plan[:credits]}, raw results #{plan[:runs]}"
if ARGV.include?("--apply")
  path = Rails.root.join("log", "drop_suggested_reviewers-#{Time.current.strftime('%Y%m%d%H%M%S')}.jsonl")
  result = File.open(path, "w") { |log| drop.apply!(log: log) }
  puts "cleaned #{result[:verdicts]} verdicts, deleted #{result[:credits]} credits, patched #{result[:runs]} raw results, " \
       "committer rows mirrored #{result[:mirrored]}; undo data in #{path}"
else
  puts "dry run; pass --apply to drop them"
end
