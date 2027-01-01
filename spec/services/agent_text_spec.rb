require "rails_helper"

RSpec.describe AgentText do
  it "takes text up to the limit, counted in characters" do
    expect(described_class.problem("\u00e9" * 5, 5)).to be_nil
    expect(described_class.problem("abcdef", 5)).to eq("is longer than 5 characters")
    expect(described_class.problem("a\nb\u200b", 5)).to be_nil
    [ nil, 1, [ "a" ] ].each { |value| expect(described_class.problem(value, 5)).to eq("is not text") }
  end

  it "takes no line breaks, control or format characters in a line" do
    expect(described_class.problem("\u00c1lvaro H. \u{1F600}", 20, line: true)).to be_nil
    [ "a\nb", "a\tb", "a\u0000", "a\u202eb", "a\u200bb", "a\u2028b", "\ufeffa", "a\u00adb" ].each do |value|
      expect(described_class.problem(value, 20, line: true)).to include("control or format"), value.inspect
    end
  end
end
