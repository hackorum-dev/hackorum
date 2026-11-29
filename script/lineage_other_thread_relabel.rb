# usage: bin/rails runner script/lineage_other_thread_relabel.rb [--apply]
relabel = Lineage::OtherThreadRelabel.new
plan = relabel.plan
puts "relabel #{plan[:relabel]} (evidence cleaned #{plan[:evidence_cleaned]}), recheck #{plan[:recheck]}, topics #{plan[:topics]}"
relabel.samples(5).each { |was, now| puts "-  #{was}\n+  #{now}\n" }
if ARGV.include?("--apply")
  path = Rails.root.join("log", "other_thread_relabel-#{Time.current.strftime('%Y%m%d%H%M%S')}.jsonl")
  result = File.open(path, "w") { |log| relabel.apply!(log: log) }
  puts "relabeled #{result[:relabeled]}, rechecks opened #{result[:rechecks]}, undo data in #{path}"
else
  puts "dry run; pass --apply to relabel and open rechecks"
end
