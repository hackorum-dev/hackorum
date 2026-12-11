# needs let(:facet) on a repo state and let(:rows): { tier => -> { row in it } },
# covering at least two tiers and leaving at least one empty
RSpec.shared_examples "a tier facet" do
  let(:blind) { described_class.new(repo_state: nil) }
  let!(:made) { rows.transform_values(&:call) }

  def tiers_of(facet)
    facet.with_tier(PatchBranch.all).to_h { |row| [ row.id, row.public_send(described_class::COLUMN) ] }
  end

  it "tags each row with its tier, and every row with the blind tier without a repo state" do
    expect(tiers_of(facet)).to eq(made.to_h { |tier, row| [ row.id, tier ] })
    expect(tiers_of(blind).values.uniq).to eq([ described_class::BLIND ])
  end

  it "filters on the known tiers only, and on nothing for none" do
    wanted = made.keys.first(2)

    expect(facet.filter(PatchBranch.all, wanted + [ "bogus" ]).pluck(:id))
      .to match_array(made.values_at(*wanted).map(&:id))
    expect(facet.filter(PatchBranch.all, [ "bogus" ]).count).to eq(made.size)
    expect(blind.filter(PatchBranch.all, [ described_class::BLIND ]).count).to eq(made.size)
  end

  it "counts every tier, zeros included, and everything as blind without a repo state" do
    zero = described_class::TIERS.index_with { 0 }

    expect(facet.counts(PatchBranch.all)).to eq(zero.merge(made.transform_values { 1 }))
    expect(blind.counts(PatchBranch.all)).to eq(zero.merge(described_class::BLIND => made.size))
  end
end
