require "rails_helper"

RSpec.describe Stats::Period::Authorship do
  let(:committer) { create(:person) }
  let(:x) { create(:person) }
  let(:y) { create(:person) }
  let(:commit) { create(:commit) }
  let(:authorship) { described_class.new(double(commits: Commit.all)) }

  def credit(person, role = "author", source: "parsed")
    create(:commit_person, commit: commit, person: person, role: role, source: source)
  end

  before { credit(committer, CommitPerson::COMMITTER) }

  it "falls back to the committer when there is no author row" do
    expect(authorship.pairs).to eq([ [ commit.id, committer.id ] ])
    expect(authorship.primary).to eq(commit.id => committer.id)
  end

  it "gives an unresolved author nil, not the committer" do
    credit(nil, source: "llm")
    expect(authorship.pairs).to eq([ [ commit.id, nil ] ])
  end

  it "treats an llm row naming the committer as no credit" do
    credit(committer, source: "llm")
    expect(authorship.pairs).to eq([ [ commit.id, committer.id ] ])
  end

  it "ignores an llm row naming the committer next to a parsed author" do
    credit(committer, source: "llm")
    credit(x)
    expect(authorship.pairs).to eq([ [ commit.id, x.id ] ])
  end

  it "credits every author, a resolved llm author included" do
    credit(x, "co_author")
    credit(y, source: "llm")
    expect(authorship.pairs).to contain_exactly([ commit.id, x.id ], [ commit.id, y.id ])
  end

  it "picks one primary author, parsed before an earlier llm row" do
    credit(y, source: "llm")
    credit(x)
    expect(authorship.primary).to eq(commit.id => x.id)
  end
end
