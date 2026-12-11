require "rails_helper"

RSpec.describe PatchCi::BaseFreshness do
  let(:repo_state) { create(:patch_ci_repo_state, master_committed_at: Time.current) }
  let(:facet) { described_class.new(repo_state: repo_state) }

  def branch_based(days_ago)
    create(:patch_branch, base_committed_at: days_ago && repo_state.master_committed_at - days_ago.days)
  end

  it_behaves_like "a tier facet" do
    let(:rows) { { "recent" => -> { branch_based(1) }, "ancient" => -> { branch_based(400) }, "unknown" => -> { branch_based(nil) } } }
  end

  it "draws the bands at the rebase window and the year mark" do
    rebase = PatchCi::Config::REBASE_AFTER_DAYS
    ancient = PatchCi::Config::ANCIENT_AFTER_DAYS
    rows = { "recent" => rebase - 1, "stale" => rebase + 1, "ancient" => ancient + 1 }.transform_values { |d| branch_based(d) }
    at_year = branch_based(ancient)

    tiers = facet.with_tier(PatchBranch.all).to_h { |row| [ row.id, row.base_tier ] }
    expect(tiers).to eq(rows.to_h { |tier, row| [ row.id, tier ] }.merge(at_year.id => "stale"))
  end
end
