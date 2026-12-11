require "rails_helper"
require "open3"

RSpec.describe "umami_human.js" do
  it "passes its node tests" do
    skip "node missing" unless system("node", "--version", out: File::NULL, err: File::NULL)

    out, status = Open3.capture2e("node", "--test", "spec/javascript/umami_human.test.mjs", chdir: Rails.root.to_s)

    expect(status).to be_success, out
  end
end
