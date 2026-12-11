require "rails_helper"

RSpec.describe MailingList, "stats_bit" do
  it "assigns the lowest free bit" do
    a = create(:mailing_list)
    b = create(:mailing_list)
    expect([ a.stats_bit, b.stats_bit ]).to eq([ 0, 1 ])
    a.destroy
    expect(create(:mailing_list).stats_bit).to eq(0)
  end

  it "keeps an explicit bit" do
    expect(create(:mailing_list, stats_bit: 5).stats_bit).to eq(5)
  end
end
