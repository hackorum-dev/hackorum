require "rails_helper"

RSpec.describe PatchStats do
  it "counts unified diff lines, skipping file headers" do
    text = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n+more\n context\n"
    expect(described_class.count(text)).to eq(added: 2, removed: 1)
  end

  it "counts normal and context diff markers" do
    text = "> a\n< b\n! c\n"
    expect(described_class.count(text)).to eq(added: 2, removed: 2)
  end

  it "returns zeros for blank text" do
    expect(described_class.count(nil)).to eq(added: 0, removed: 0)
    expect(described_class.count("")).to eq(added: 0, removed: 0)
  end
end
