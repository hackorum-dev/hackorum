# Usage: bin/rails runner script/feature_area_export.rb OUT.jsonl [--since YYYY-MM-DD]
usage = "usage: bin/rails runner script/feature_area_export.rb OUT.jsonl [--since YYYY-MM-DD]"
args = ARGV.dup
since = "2023-05-22"
if (i = args.index("--since"))
  since = args[i + 1] or abort usage
  args.slice!(i, 2)
end
path = args.shift or abort usage
abort usage if args.any?

n = 0
File.open(path, "w") do |f|
  FeatureGroups::AreaExport.rows(since: Time.zone.parse(since) || abort(usage)).each do |row|
    f.puts(row.to_json)
    n += 1
  end
end
puts "wrote #{n} rows to #{path}"
