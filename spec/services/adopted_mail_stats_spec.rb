require "rails_helper"

RSpec.describe "Stats after a delayed list return", type: :request do
  let(:list) { create(:mailing_list, post_address: "list@lists.postgresql.org", stats_bit: 0) }
  let(:sender) { create(:alias, email: "sender@example.org") }
  let(:old) { Time.utc(2023, 12, 31, 23, 55) }
  let(:parent) { create(:message, message_id: "parent@x", created_at: old - 1.hour, mailing_lists: [ list ]) }
  let!(:pending) do
    create(:message, topic: parent.topic, sender: sender, sender_person: sender.person, state: "pending",
      message_id: "<test@x>", reply_to: parent, reply_to_message_id: "parent@x", created_at: old,
      sent_to_address: list.post_address, sent_at: old, body: "Body", subject: "Hello")
  end
  def confirm(id, date)
    raw = list_mail(id: id, from: sender.email, headers: "In-Reply-To: <parent@x>", date: date.rfc2822)
    expect(EmailIngestor.new.ingest_raw(raw, mailing_list: list, verified_list: list, trust_date: true)).to eq(pending)
  end

  it "refreshes an adopted child's closed cycle" do
    (16..20).each { |n| create(:release_tag, name: "REL_#{n}_BETA1", released_at: Time.utc(2007+n, 1, 1)) }
    child = create(:message, reply_to_message_id: "rewrite@x", created_at: old + 15.minutes)
    source = child.topic_id
    FeatureStats::Facts.rebuild!("pg18")
    expect(FeatureThreadCycle.where(cycle: "pg18").pluck(:topic_id)).to eq([ source ])
    confirm("rewrite@x", old + 1.minute)
    expect(child.reload.topic_id).to eq(parent.topic_id)
    FeatureFactsJob.perform_now
    read = -> { FeatureThreadCycle.where(cycle: "pg18").pluck(:topic_id, :messages, :first_message_at) }
    periodic = read.call
    FeatureStats::Facts.rebuild!("pg18")
    expect(periodic).to eq(read.call)
  end
end
