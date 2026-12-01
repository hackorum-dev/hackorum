require "rails_helper"

RSpec.describe Triage::Setup do
  it "creates the bot and the 15 tags, twice without harm" do
    bot = described_class.call!
    expect(bot).to have_attributes(username: "hackorum-triage", person_id: nil, password_digest: nil)
    expect(GlobalTag.active.where(name: Triage::TAGS).count).to eq(15)
    expect(Triage.ready?).to be(true)
    expect { described_class.call! }.not_to change(User, :count)
  end

  it "is a different user than the classify bot" do
    Classify::Setup.call!
    expect(described_class.call!.id).not_to eq(Classify.bot_user.id)
  end

  it "refuses to adopt a real account" do
    create(:user, username: "hackorum-triage", password: "x" * 12)
    expect { described_class.call! }.to raise_error(BotAccount::Error, /looks like a real account/)
  end

  it "unretires its tags" do
    described_class.call!
    GlobalTag.find_by!(name: "has-test").retire!
    expect(Triage.ready?).to be(false)
    described_class.call!
    expect(Triage.ready?).to be(true)
  end

  it "has no bot before setup" do
    expect(Triage.bot_user_id).to be_nil
    expect { Triage.bot_user }.to raise_error(ActiveRecord::RecordNotFound)
    expect(Triage.ready?).to be(false)
  end

  it "groups the tags in order" do
    expect(Triage::TAGS).to eq(Triage::REPRO_TAGS + Triage::VERDICT_TAGS + Triage::IMPACT_TAGS + Triage::FLAG_TAGS)
    expect(Triage::TAGS.size).to eq(15)
  end

  describe ".publish?" do
    it "is off by default" do
      with_env("TRIAGE_PUBLISH" => nil) { expect(Triage.publish?).to be(false) }
    end

    it "is on with TRIAGE_PUBLISH=1" do
      with_env("TRIAGE_PUBLISH" => "1") { expect(Triage.publish?).to be(true) }
    end
  end
end
