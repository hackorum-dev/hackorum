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
end
