require "rails_helper"

RSpec.describe ApplicationHelper, type: :helper do
  it "escapes the page title once" do
    helper.content_for(:title, 'A & B <x>')

    expect(helper.content_tag(:title, helper.meta_title)).to eq("<title>[DEV] A &amp; B &lt;x&gt; - Hackorum</title>")
  end
end
