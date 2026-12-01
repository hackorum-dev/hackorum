require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Box::Lock do
  it "refuses a second holder" do
    Dir.mktmpdir do |root|
      described_class.hold(root) do
        expect { described_class.hold(root) { } }.to raise_error(Triage::Box::Lock::Busy)
      end
      expect { described_class.hold(root) { } }.not_to raise_error
    end
  end

  it "lists parked jobs" do
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p("#{root}/jobs/12/3")
      FileUtils.mkdir_p("#{root}/jobs/12/4")
      FileUtils.touch("#{root}/jobs/12/3/parked")
      expect(described_class.parked(root)).to eq([ "#{root}/jobs/12/3" ])
    end
  end
end
