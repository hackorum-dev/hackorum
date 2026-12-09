namespace :bugs do
  desc "Create bug states for triaged topics that have none"
  task backfill: :environment do
    puts Bugs::Seed.backfill!
  end

  desc "Rebuild bug thread facts"
  task facts: :environment do
    puts Bugs::ThreadFacts.rebuild!
  end
end
