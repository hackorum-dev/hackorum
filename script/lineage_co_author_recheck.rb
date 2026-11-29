# usage: bin/rails runner script/lineage_co_author_recheck.rb [--apply]
recheck = Lineage::CoAuthorRecheck.new
plan = recheck.plan
puts "commits #{plan[:commits]}, topics #{plan[:topics]}, est input tokens #{plan[:est_input_tokens]}"
recheck.samples.each { |t, c, names| puts "  topic #{t} commit #{c}: #{names.join(' / ')}" }
if ARGV.include?("--apply")
  puts "rechecks opened: #{recheck.apply!}"
else
  puts "dry run; pass --apply to open rechecks"
end
