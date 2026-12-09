require "rails_helper"

RSpec.describe BugThreadFactsJob do
  it "rebuilds thread facts" do
    expect(Bugs::ThreadFacts).to receive(:rebuild!)
    described_class.perform_now
  end
end
