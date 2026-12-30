# frozen_string_literal: true

require "rails_helper"

RSpec.describe ArchivePersonClaim do
  let(:now) { Time.utc(2026, 6, 15, 12, 0, 0) }
  let(:topic) { create(:topic) }

  def add_sent_message(sender_alias, created_at:, updated_at: created_at, trusted_author: true, state: Message::STATE_SENT)
    msg = create(
      :message,
      topic: topic,
      sender_alias: sender_alias,
      created_at: created_at,
      updated_at: updated_at,
      trusted_author: trusted_author,
      state: state
    )
    msg.update_columns(created_at: created_at, updated_at: updated_at, trusted_author: trusted_author, state: state)
    msg
  end

  describe ".active_established_sender?" do
    let(:person) { create(:person) }
    let!(:claimed_alias) { create(:alias, person: person, email: "work@example.com", name: "Alice Work") }
    let!(:other_alias) { create(:alias, person: person, email: "other@example.com", name: "Alice Other") }

    it "allows the single-historical-row 18-month case when no other address posted newer trusted mail" do
      add_sent_message(claimed_alias, created_at: now - 18.months, updated_at: now - 18.months)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(true)
    end

    it "handles valid addresses containing '?' or ':' without confusing SQL placeholder binding" do
      %w[work?office@example.com work:office@example.com].each do |addr|
        p = create(:person)
        al = create(:alias, person: p, email: addr, name: "Special #{addr}")
        create(:alias, person: p, email: "other-#{addr}", name: "Other #{addr}")
        add_sent_message(al, created_at: now - 18.months, updated_at: now - 18.months)

        expect(described_class.active_established_sender?(p, addr, now: now)).to be(true)
      end
    end

    it "allows an active multi-address sender with established history within 1 year of another address" do
      add_sent_message(claimed_alias, created_at: now - 8.months, updated_at: now - 8.months)
      add_sent_message(claimed_alias, created_at: now - 2.weeks, updated_at: now - 2.weeks)
      add_sent_message(other_alias, created_at: now - 1.month, updated_at: now - 1.month)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(true)
    end

    it "refuses mention-only aliases with no sent messages" do
      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "refuses pending-only messages" do
      add_sent_message(claimed_alias, created_at: now - 10.months, updated_at: now - 10.months, state: Message::STATE_PENDING)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "refuses addresses inactive for more than 2 years" do
      add_sent_message(claimed_alias, created_at: now - 2.years - 1.day, updated_at: now - 2.years - 1.day)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "ignores future-dated messages beyond now + 1.day" do
      add_sent_message(claimed_alias, created_at: now + 2.days, updated_at: now - 10.months)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "refuses when all sent messages on the claimed address have trusted_author: false" do
      add_sent_message(claimed_alias, created_at: now - 12.months, updated_at: now - 12.months, trusted_author: false)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "ignores trusted_author: false rows on another address of the Person so untrusted mail cannot DoS-supersede" do
      add_sent_message(claimed_alias, created_at: now - 18.months, updated_at: now - 18.months, trusted_author: true)
      add_sent_message(other_alias, created_at: now - 1.day, updated_at: now - 1.day, trusted_author: false)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(true)
    end

    it "refuses when superseded by a newer trusted address on the same Person" do
      add_sent_message(claimed_alias, created_at: now - 18.months, updated_at: now - 18.months)
      add_sent_message(other_alias, created_at: now - 1.month, updated_at: now - 1.month)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "blocks the 1-mail supersession bypass using established pre-6-month history" do
      # Claimed address has an established post 18 months ago, superseded by other_alias 1 day ago,
      # plus 1 fresh post from claimed_alias 1 hour ago attempting to bypass supersession.
      add_sent_message(claimed_alias, created_at: now - 18.months, updated_at: now - 18.months)
      add_sent_message(other_alias, created_at: now - 1.day, updated_at: now - 1.day)
      add_sent_message(claimed_alias, created_at: now - 1.hour, updated_at: now - 1.hour)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "blocks immediate live-mail self-bootstrapping with only recent (< 6 months) posts" do
      add_sent_message(claimed_alias, created_at: now - 2.months, updated_at: now - 2.months)
      add_sent_message(claimed_alias, created_at: now - 1.day, updated_at: now - 1.day)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "blocks freshly backdated Date headers (created_at < now - 6.months AND updated_at > now - 6.months)" do
      add_sent_message(claimed_alias, created_at: now - 12.months, updated_at: now - 1.day)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "refuses when there is no established post in [now - 2.years, now - 6.months]" do
      add_sent_message(claimed_alias, created_at: now - 3.years, updated_at: now - 3.years)
      add_sent_message(claimed_alias, created_at: now - 2.months, updated_at: now - 2.months)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "refuses recent dormancy revival (gap > 2 years ending at curr >= now - 2.years)" do
      add_sent_message(claimed_alias, created_at: now - 4.years, updated_at: now - 4.years)
      add_sent_message(claimed_alias, created_at: now - 1.year, updated_at: now - 1.year)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(false)
    end

    it "allows an exact 2-year gap and refuses a 2-year-plus-1-day gap" do
      add_sent_message(claimed_alias, created_at: now - 3.years, updated_at: now - 3.years)
      add_sent_message(claimed_alias, created_at: now - 1.year, updated_at: now - 1.year)
      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(true)

      person2 = create(:person)
      al2 = create(:alias, person: person2, email: "gap@example.com", name: "Gap")
      create(:alias, person: person2, email: "gap-other@example.com", name: "Gap Other")
      add_sent_message(al2, created_at: now - 3.years - 1.day, updated_at: now - 3.years - 1.day)
      add_sent_message(al2, created_at: now - 1.year, updated_at: now - 1.year)
      expect(described_class.active_established_sender?(person2, "gap@example.com", now: now)).to be(false)
    end

    it "does not disqualify for an ancient > 2-year gap whose revival happened more than 2 years ago" do
      add_sent_message(claimed_alias, created_at: now - 8.years, updated_at: now - 8.years)
      add_sent_message(claimed_alias, created_at: now - 4.years, updated_at: now - 4.years)
      add_sent_message(claimed_alias, created_at: now - 2.years - 3.months, updated_at: now - 2.years - 3.months)
      add_sent_message(claimed_alias, created_at: now - 1.year, updated_at: now - 1.year)

      expect(described_class.active_established_sender?(person, "work@example.com", now: now)).to be(true)
    end
  end

  describe ".read_only_check" do
    it "allows un-guarded single-email persons with multiple display names even when mention-only" do
      person = create(:person)
      create(:alias, person: person, email: "Solo@Example.com", name: "Solo One")
      create(:alias, person: person, email: "solo@example.com", name: "Solo Two")

      expect(person).not_to be_guarded
      expect(described_class.read_only_check("solo@example.com", now: now)).to eq(:ok)
    end

    it "guards single-email persons with any ContributorMembership" do
      ContributorMembership.contributor_types.each_key do |ctype|
        person = create(:person)
        create(:alias, person: person, email: "#{ctype}@example.com", name: ctype)
        ContributorMembership.create!(person: person, contributor_type: ctype)

        expect(person).to be_guarded
        expect(described_class.read_only_check("#{ctype}@example.com", now: now)).to eq(:guarded_refused)
      end
    end

    it "refuses when aliases span multiple Persons and any guarded Person fails" do
      p1 = create(:person)
      a1 = create(:alias, person: p1, email: "shared@example.com", name: "Shared One")
      create(:alias, person: p1, email: "p1-alt@example.com", name: "P1 Alt")
      add_sent_message(a1, created_at: now - 12.months, updated_at: now - 12.months)

      p2 = create(:person)
      create(:alias, person: p2, email: "shared@example.com", name: "Shared Two")
      ContributorMembership.create!(person: p2, contributor_type: "committer")

      expect(described_class.read_only_check("shared@example.com", now: now)).to eq(:guarded_refused)
    end

    it "ignores the caller's own Person when exclude_person_id is given" do
      own_person = create(:person)
      create(:alias, person: own_person, email: "own@example.com", name: "Own")
      ContributorMembership.create!(person: own_person, contributor_type: "core_team")

      expect(described_class.read_only_check("own@example.com", exclude_person_id: own_person.id, now: now)).to eq(:ok)
    end
  end

  describe "EmailClaimLock lock-order restart" do
    it "restarts from scratch when a later iteration discovers a lower Person id than already locked" do
      low = create(:person)
      high = create(:person)
      create(:alias, person: high, email: "restart@example.com", name: "Restart")

      calls = 0
      allow(Alias).to receive(:by_email).with("restart@example.com").and_wrap_original do |orig, email|
        calls += 1
        rel = orig.call(email)
        if calls == 2
          # Simulate concurrent merge moving the alias to a strictly lower person_id
          Alias.where(person_id: high.id).update_all(person_id: low.id)
        end
        rel
      end

      yielded = nil
      EmailClaimLock.with_lock("restart@example.com") do |normalized|
        yielded = normalized
      end

      expect(yielded).to eq("restart@example.com")
      expect(calls).to be >= 3
    end

    it "raises ActiveRecord::Deadlocked when lock-order retries are exhausted" do
      low = create(:person)
      high = create(:person)
      al = create(:alias, person: high, email: "exhaust@example.com", name: "Exhaust")

      # On every attempt, first iteration sees high, second iteration sees low
      step = 0
      allow(Alias).to receive(:by_email).with("exhaust@example.com").and_wrap_original do |orig, email|
        step += 1
        target_id = step.odd? ? high.id : low.id
        al.update_columns(person_id: target_id)
        orig.call(email)
      end

      expect {
        EmailClaimLock.with_lock("exhaust@example.com") { nil }
      }.to raise_error(ActiveRecord::Deadlocked)
    end
  end
end
