require "rails_helper"

RSpec.describe CommitImport::PersonOverrides do
  describe ".email_for" do
    it "maps a misspelled name when there is no email" do
      key, value = described_class::NAMES.first
      expect(described_class.email_for(nil, "  #{key.upcase} ")).to eq(value)
    end
  end

  it "stores lowercased keys and email values" do
    maps = described_class::EMAILS.merge(described_class::NAMES)
    expect(maps.keys.reject { |k| k == k.downcase.squeeze(" ").strip }).to be_empty
    expect(maps.values.reject { |v| v.match?(/\A[^@\s]+@[^@\s]+\z/) }).to be_empty
    expect(described_class::EMAILS.select { |k, v| k == v }).to be_empty
  end
end
