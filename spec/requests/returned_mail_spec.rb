require "rails_helper"

RSpec.describe "Returned mail in the archive and API", type: :request do
  def snapshot(message)
    {
      mail: message.reload.attributes.slice(*%w[message_id subject body body_search_length is_patch_submission
                                               sender_id sender_person_id topic_id reply_to_id reply_to_message_id created_at state]),
      files: message.attachments.order(:id).pluck(:file_name, :content_type, :body, :byte_size),
      paths: message.patch_submission_files.order(:path).pluck(:path),
      mentions: message.mentioned_aliases.order(:email).pluck(:email),
      links: TopicLink.where(ref_type: "Message", ref_id: message.id).order(:direction).pluck(:topic_id, :other_topic_id, :direction),
      lists: message.mailing_list_ids,
      last: message.topic.reload.last_message_at
    }
  end

  it "matches a fresh import of a rewritten reply with a text patch and a link" do
    date = 1.hour.ago.change(usec: 0)
    list = create(:mailing_list, post_address: "list@lists.postgresql.org")
    sender = create(:alias, email: "sender@example.org")
    parent = create(:message, message_id: "parent@x", created_at: date + 5.minutes)
    target = create(:message, message_id: "target@example.org")
    text = "See https://postgr.es/m/target@example.org\r\n\r\nThanks.\r\n"
    patch = "diff --git a/src/main.c b/src/main.c\r\n--- a/src/main.c\r\n+++ b/src/main.c\r\n@@ -1 +1 @@\r\n-a\r\n+b\r\n"
    raw = [ "From: #{sender.name} <#{sender.email}>", "To: #{list.post_address}, reader@example.org", "Cc: third@example.org", "Subject: Re: patch",
            "Date: #{date.rfc2822}", "Message-ID: <delivered@x>", "In-Reply-To: <parent@x>",
            "Content-Type: multipart/mixed; boundary=z", "", "--z", "Content-Type: text/plain; charset=utf-8", "", text,
            "--z", "Content-Type: text/plain; charset=us-ascii; name=a.patch", "Content-Disposition: attachment; filename=a.patch",
            "", patch, "--z--", "" ].join("\r\n")
    deliver = -> { EmailIngestor.new.ingest_raw(raw, mailing_list: list, verified_list: list, trust_date: true) }
    expected = nil
    Message.transaction(requires_new: true) do
      expected = snapshot(deliver.call)
      raise ActiveRecord::Rollback
    end

    pending = create(:message, topic: parent.topic.reload, sender: sender, sender_person: sender.person, state: "pending",
                     message_id: "<old@x>", reply_to: parent, reply_to_message_id: "parent@x", subject: "Re: patch", body: text,
                     sent_to_address: list.post_address, sent_at: Time.current)
    file = create(:attachment, message: pending, file_name: "a.patch", content_type: "text/plain", body: Base64.encode64(patch))
    paths = pending.patch_submission_files.pluck(:id)
    TopicLinks.link!(parent.topic, target.topic, kind: "mention", ref: pending, direction: "out")
    link = TopicLink.find_by!(ref: pending, direction: "out")
    TopicLink.where(ref: pending, direction: "in").delete_all
    expect(deliver.call).to eq(pending)
    expect(snapshot(pending)).to eq(expected)
    expect(pending.topic.last_message_id).to eq(parent.id)
    expect(pending.mentioned_aliases.pluck(:email)).to contain_exactly("reader@example.org", "third@example.org")
    expect(TopicLink.where(ref: pending).count).to eq(2)
    expect { link.reload }.not_to change { link.created_at }
    expect(paths).not_to be_empty
    expect(pending.patch_submission_files.pluck(:id)).to eq(paths)
    expect { deliver.call }.not_to change { snapshot(pending) }

    get "/api/v1/messages/#{pending.id}", params: { body: "full" }
    expect(response.parsed_body).to include("created_at" => date.utc.iso8601(3), "body" => expected[:mail]["body"])
    get "/api/v1/attachments/#{file.id}"
    expect(response.parsed_body).to include("content_type" => expected[:files].sole[1], "byte_size" => expected[:files].sole.last)
    get "/api/v1/attachments/#{file.id}/content"
    expect(response.body).to eq(Base64.decode64(expected[:files].sole[2]))
  end
end
