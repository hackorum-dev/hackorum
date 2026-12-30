require "rails_helper"

RSpec.describe Person do
  describe "#find_best_default_alias" do
    let(:person) { create(:person) }

    it "prefers a real name over a busier bare address or Noname" do
      create(:alias, person: person, name: "tanghy@example.com", sender_count: 50)
      create(:alias, person: person, name: "Noname", sender_count: 80)
      real = create(:alias, person: person, name: "Tang, Haiying", sender_count: 2)
      expect(person.find_best_default_alias).to eq(real)
    end

    it "takes a bare address over Noname, and senders first" do
      create(:alias, person: person, name: "Noname", sender_count: 80)
      quiet = create(:alias, person: person, name: "a@example.com", sender_count: 0)
      expect(person.find_best_default_alias).to eq(quiet)
      busy = create(:alias, person: person, name: "b@example.com", sender_count: 3)
      expect(person.find_best_default_alias).to eq(busy)
    end

    it "keeps the current default when only mention-only Noname aliases exist" do
      kept = create(:alias, person: person, name: "Noname", created_at: 1.day.ago)
      create(:alias, person: person, name: "Noname", created_at: 1.year.ago)
      person.update!(default_alias: kept)
      expect(person.find_best_default_alias).to eq(kept)
    end
  end

  describe "#guarded?" do
    it "is false for a single normalized email (even with multiple display names) and no contributor membership" do
      person = create(:person)
      create(:alias, person: person, name: "Alice", email: "Alice@Example.com")
      create(:alias, person: person, name: "A. Smith", email: " alice@example.com ")

      expect(person).not_to be_guarded
    end

    it "is true when a person has more than one distinct normalized email" do
      person = create(:person)
      create(:alias, person: person, name: "Alice", email: "a@example.com")
      create(:alias, person: person, name: "Alice", email: "b@example.com")

      expect(person).to be_guarded
    end

    it "is true when a person has any contributor membership" do
      person = create(:person)
      create(:alias, person: person, name: "Alice", email: "a@example.com")
      ContributorMembership.create!(person: person, contributor_type: "past_significant_contributor")

      expect(person).to be_guarded
    end
  end

  describe "#attach_alias!" do
    it "raises when moving an alias out of a guarded multi-email person" do
      source = create(:person)
      a1 = create(:alias, person: source, name: "One", email: "one@example.com")
      create(:alias, person: source, name: "Two", email: "two@example.com")
      target = create(:person)

      expect {
        target.attach_alias!(a1)
      }.to raise_error(Person::AttachAliasError)
      expect(a1.reload.person_id).to eq(source.id)
    end

    it "raises and never copies contributor memberships from a contributor person" do
      source = create(:person)
      al = create(:alias, person: source, name: "Contrib", email: "contrib@example.com")
      ContributorMembership.create!(person: source, contributor_type: "committer")
      target = create(:person)

      expect {
        target.attach_alias!(al)
      }.to raise_error(Person::AttachAliasError)
      expect(al.reload.person_id).to eq(source.id)
      expect(target.contributor_memberships.reload).to be_empty
    end

    it "raises when moving an alias out of a person referenced by an active or inactive user" do
      source = create(:person)
      al = create(:alias, person: source, name: "Legacy", email: "legacy@example.com")
      create(:user, person: source, verified_at: nil, deleted_at: nil)
      target = create(:person)

      expect {
        target.attach_alias!(al)
      }.to raise_error(Person::AttachAliasError)
      expect(al.reload.person_id).to eq(source.id)
    end

    it "moves an alias from an un-guarded unowned person and cleans up the orphan" do
      source = create(:person)
      al = create(:alias, person: source, name: "Solo", email: "solo@example.com")
      aff = PersonAffiliation.create!(person: source, company: "SoloCo", source: "manual")
      source.affiliations.load
      target = create(:person)
      user = create(:user, person: target)

      target.attach_alias!(al, user: user)

      expect(al.reload.person_id).to eq(target.id)
      expect(al.user_id).to eq(user.id)
      expect(PersonAffiliation.find_by(id: aff.id)&.person_id).to eq(target.id)
      expect(Person.find_by(id: source.id)).to be_nil
    end
  end

  describe "#absorb!" do
    def count_sql_queries
      count = 0
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]
        next if payload[:sql].start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE SAVEPOINT")

        count += 1
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      count
    end

    it "refuses absorbing self or a source person referenced by any user" do
      person = create(:person)
      expect { person.absorb!(person) }.to raise_error(Person::AbsorbError)

      source = create(:person)
      create(:user, person: source, verified_at: nil)
      expect { person.absorb!(source) }.to raise_error(Person::AbsorbError)
    end

    it "preserves a non-nil target default_alias_id" do
      target = create(:person)
      kept_default = create(:alias, person: target, name: "Kept", email: "kept@example.com")
      target.update!(default_alias_id: kept_default.id)

      source = create(:person)
      create(:alias, person: source, name: "Source", email: "source@example.com", sender_count: 100)

      target.absorb!(source)

      expect(target.reload.default_alias_id).to eq(kept_default.id)
      expect(Person.find_by(id: source.id)).to be_nil
    end

    it "keeps moved contributor_memberships and affiliations when they were preloaded on source" do
      target = create(:person)
      source = create(:person)
      cm = ContributorMembership.create!(person: source, contributor_type: "committer")
      aff = PersonAffiliation.create!(person: source, company: "Acme", source: "manual")

      source.contributor_badge
      source.affiliations.load

      target.absorb!(source)

      expect(ContributorMembership.find_by(id: cm.id)&.person_id).to eq(target.id)
      expect(PersonAffiliation.find_by(id: aff.id)&.person_id).to eq(target.id)
      expect(target.contributor_memberships.pluck(:contributor_type)).to eq([ "committer" ])
      expect(target.affiliations.pluck(:company)).to eq([ "Acme" ])
    end

    it "matches Topic#update_denormalized_counts! for overlap, moved-only, and changed contributor type topics" do
      target = create(:person)
      target_alias = create(:alias, person: target, name: "Target", email: "t@example.com")
      ContributorMembership.create!(person: target, contributor_type: "significant_contributor")

      source = create(:person)
      source_alias = create(:alias, person: source, name: "Source", email: "s@example.com")
      ContributorMembership.create!(person: source, contributor_type: "committer")

      other = create(:person)
      other_alias = create(:alias, person: other, name: "Other", email: "o@example.com")

      # 1. Overlap topic: both target and source participated
      overlap_topic = create(:topic, creator_alias: target_alias)
      create(:message, topic: overlap_topic, sender_alias: target_alias, created_at: 5.days.ago)
      create(:message, topic: overlap_topic, sender_alias: source_alias, created_at: 2.days.ago)
      create(:message, topic: overlap_topic, sender_alias: other_alias, created_at: 1.day.ago)
      overlap_topic.recalculate_participants!

      # 2. Target pre-existing topic: contributor type upgrades from significant_contributor to committer
      target_only_topic = create(:topic, creator_alias: target_alias)
      create(:message, topic: target_only_topic, sender_alias: target_alias, created_at: 4.days.ago)
      target_only_topic.recalculate_participants!

      # 3. Source moved-only topic with same highest contributor rank (committer)
      source_only_topic = create(:topic, creator_alias: source_alias)
      create(:message, topic: source_only_topic, sender_alias: source_alias, created_at: 3.days.ago)
      source_only_topic.recalculate_participants!

      # Also test moved-only topic when neither person is a contributor (no recount needed)
      plain_target = create(:person)
      plain_target_alias = create(:alias, person: plain_target, name: "PT", email: "pt@example.com")
      plain_source = create(:person)
      plain_source_alias = create(:alias, person: plain_source, name: "PS", email: "ps@example.com")
      moved_only_plain_topic = create(:topic, creator_alias: plain_source_alias)
      create(:message, topic: moved_only_plain_topic, sender_alias: plain_source_alias, created_at: 3.days.ago)
      moved_only_plain_topic.recalculate_participants!

      target.absorb!(source)
      plain_target.absorb!(plain_source)

      columns = %i[participant_count contributor_participant_count highest_contributor_type last_sender_person_id message_count]
      [ overlap_topic, target_only_topic, source_only_topic, moved_only_plain_topic ].each do |topic|
        after_absorb = topic.reload.slice(*columns)
        topic.update_denormalized_counts!
        after_recount = topic.reload.slice(*columns)
        expect(after_absorb).to eq(after_recount)
      end

      expect(overlap_topic.reload.participant_count).to eq(2)
      expect(overlap_topic.contributor_participant_count).to eq(1)
      expect(overlap_topic.highest_contributor_type).to eq("committer")
      expect(target_only_topic.reload.highest_contributor_type).to eq("committer")
      expect(source_only_topic.reload.highest_contributor_type).to eq("committer")
      expect(moved_only_plain_topic.reload.participant_count).to eq(1)
      expect(moved_only_plain_topic.last_sender_person_id).to eq(plain_target.id)
    end

    it "uses constant SQL query count that does not grow with topic count" do
      def build_absorb_fixture(topic_count)
        target = create(:person)
        target_alias = create(:alias, person: target)
        source = create(:person)
        source_alias = create(:alias, person: source)
        ContributorMembership.create!(person: source, contributor_type: "committer")

        topic_count.times do |i|
          topic = create(:topic, creator_alias: source_alias)
          create(:message, topic: topic, sender_alias: source_alias, created_at: (i + 1).days.ago)
          if i.even?
            create(:message, topic: topic, sender_alias: target_alias, created_at: (i + 1).days.ago + 1.hour)
          end
        end

        [ target, source ]
      end

      t_small, s_small = build_absorb_fixture(2)
      small_queries = count_sql_queries { t_small.absorb!(s_small) }

      t_large, s_large = build_absorb_fixture(20)
      large_queries = count_sql_queries { t_large.absorb!(s_large) }

      expect(large_queries).to eq(small_queries)
    end
  end
end
