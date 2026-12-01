require "rails_helper"

RSpec.describe BotAccount do
  it "creates a person-less bot with a reserved name, twice without harm" do
    bot = described_class.ensure!("some-bot")
    expect(bot).to have_attributes(username: "some-bot", person_id: nil, password_digest: nil)
    expect(NameReservation.find_by(name: "some-bot")).to have_attributes(owner_type: "User", owner_id: bot.id)
    expect(described_class.ensure!("some-bot")).to eq(bot)
  end

  it "refuses a real account" do
    real = create(:user, username: "some-bot", password: "x" * 12)
    expect { described_class.ensure!("some-bot") }.to raise_error(described_class::Error, /user #{real.id}.*real account/)
  end

  it "refuses a name reserved by someone else" do
    NameReservation.create!(name: "some-bot", owner_type: "MailboxAddress", owner_id: 5)
    expect { described_class.ensure!("some-bot") }.to raise_error(described_class::Error, /reserved by MailboxAddress 5/)
  end

  it "takes over a system reservation" do
    NameReservation.create!(name: "some-bot", owner_type: "System", owner_id: 0)
    bot = described_class.ensure!("some-bot")
    expect(NameReservation.where(name: "some-bot").sole).to have_attributes(owner_type: "User", owner_id: bot.id)
  end
end
