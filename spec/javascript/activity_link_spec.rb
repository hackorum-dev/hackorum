require "rails_helper"
require "open3"

RSpec.describe "activity_link_controller.js" do
  it "passes its node tests" do
    skip "node missing" unless system("node", "--version", out: File::NULL, err: File::NULL)

    out, status = Open3.capture2e("node", "--test", "spec/javascript/activity_link.test.mjs", chdir: Rails.root.to_s)

    expect(status).to be_success, out
  end
end
