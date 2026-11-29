# usage: bin/rails runner script/fix_default_aliases.rb [--apply]
# Re-picks the default alias of people shown as Noname or a bare address
# while they have an alias with a real name.
apply = ARGV.include?("--apply")
people = Person.joins("JOIN aliases d ON d.id = people.default_alias_id")
               .where("d.name = 'Noname' OR d.name LIKE '%@%'")
               .where("EXISTS (SELECT 1 FROM aliases a WHERE a.person_id = people.id AND a.name <> 'Noname' AND a.name NOT LIKE '%@%')")
total = people.count
changed = 0
people.includes(:default_alias, :user).find_each do |person|
  best = person.find_best_default_alias
  next if best.nil? || best.id == person.default_alias_id

  changed += 1
  puts "#{person.id}#{' (user)' if person.user}: #{person.default_alias.name} -> #{best.name}" if changed <= 15
  person.update!(default_alias: best) if apply
end
puts "#{total} candidates, #{changed} #{apply ? 'changed' : 'to change'}"
puts "dry run; pass --apply to write" unless apply
