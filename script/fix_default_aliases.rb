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
  # the primary address of an account is up to its user
  next if person.user && !best.same_address?(person.default_alias)

  changed += 1
  puts "#{person.id}#{' (user)' if person.user}: #{person.default_alias.name} -> #{best.name}" if changed <= 15
  person.update!(default_alias: best) if apply
end
puts "#{total} candidates, #{changed} #{apply ? 'changed' : 'to change'}"

# llm credits copied the name of the message they point at, Noname or an address
placeholder = <<~SQL
  FROM people p JOIN aliases d ON d.id = p.default_alias_id
  WHERE p.id = commit_people.person_id AND commit_people.source = 'llm'
    AND (commit_people.raw_name = 'Noname' OR commit_people.raw_name LIKE '%@%')
    AND d.name <> 'Noname' AND d.name NOT LIKE '%@%'
SQL
db = ActiveRecord::Base.connection
renamed = db.select_value("SELECT COUNT(*) FROM commit_people WHERE EXISTS (SELECT 1 #{placeholder})").to_i
db.exec_update("UPDATE commit_people SET raw_name = d.name #{placeholder}") if apply
puts "#{renamed} llm credits #{apply ? 'renamed' : 'to rename'}"
puts "dry run; pass --apply to write" unless apply
