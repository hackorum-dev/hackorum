require "rails_helper"

RSpec.describe "Message batch versions", type: :request do
  let(:topic) { create(:topic) }
  let!(:parent) { create(:message, topic: topic, message_id: "parent@x") }
  let(:list) { create(:mailing_list, post_address: "list@example.org") }
  let!(:msg) do
    create(:message, topic: topic, sender: create(:alias, email: "sender@example.org"), state: "pending",
           message_id: "<test@x>", reply_to: parent, reply_to_message_id: "parent@x",
           sent_to_address: list.post_address, sent_at: Time.current, body: "old content")
  end

  def batch
    get topic_path(topic)
    expect(response).to be_successful
    Nokogiri::HTML(response.body).at_css("[data-batch-loader-url-value]")["data-batch-loader-url-value"]
  end

  it "does not cache pending mail and changes the URL on delivery and merge" do
    old = batch
    expect(old).to match(%r{/v2/[0-9a-f]{32}\z})
    get old, params: { ids: "#{parent.id},-1" }
    expect(response.headers["Cache-Control"]).to include("no-store")
    get old, params: { ids: msg.id }
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.body).to include("old content")
    raw = list_mail(id: "test@x", from: msg.sender.email, headers: "In-Reply-To: <parent@x>",
                    date: Time.current.rfc2822, body: "corrected content")
    expect {
      EmailIngestor.new.ingest_raw(raw, mailing_list: list, verified_list: list, trust_date: true)
    }.not_to change { msg.reload.updated_at }
    current = batch
    expect(current).not_to eq(old)
    get current, params: { ids: msg.id }
    expect(response.body).to include("corrected content")
    expect(response.headers["Cache-Control"]).to include("private", "max-age=#{1.year.to_i}")
    get old, params: { ids: msg.id }
    expect(response.headers["Cache-Control"]).to include("no-store")
    other = create(:topic, :with_messages)
    expect(TopicMergeService.new(source_topic: other, target_topic: topic, merged_by: nil, automatic: true).call).to be_success
    expect(batch).not_to eq(current)
  end
end
