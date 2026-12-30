require "rails_helper"

RSpec.describe "Thread rendering limits", type: :request do
  let(:message) { create(:message) }
  let(:topic) { message.topic }

  it "isolates a formatter error and escapes the whole affected body" do
    message.update!(body: "<script>bad</script>\nsecond line")
    create(:message, topic:, reply_to: message, body: "next https://example.com/")
    allow_any_instance_of(QuotedEmailFormatter).to receive(:quote_header?).and_wrap_original do |method, text|
      raise "format error" if text.include?("bad")
      method.call(text)
    end

    get topic_path(topic)
    expect(response.body).to include("&lt;script&gt;bad&lt;/script&gt;\nsecond line", 'href="https://example.com/"')
  end

  it "loads only a byte prefix and preserves complete characters on each display path" do
    prefix = "a" * (1.megabyte - 3) + "\u00e9"
    message.update_column(:body, prefix + "\u20acEND")
    row = Message.for_display.find(message.id)
    expect(row.body_prefix.bytesize).to eq(1.megabyte)
    expect(row.attributes.keys & %w[body body_tsv]).to be_empty

    [ topic_path(topic), message_content_path(message), message_batch_topic_path(topic, ids: message.id) ].each do |path|
      get path
      expect(response.body).to include("aa\u00e9</pre>", "Message truncated.")
      expect(response.body).not_to include("\u20acEND")
    end
  end

  it "omits oversized previews and incomplete totals but keeps downloads" do
    patch = create(:attachment, :patch_file, message:)
    log = create(:attachment, :text_file, message:)
    large = "A" * (2.megabytes + 4)
    log.update_column(:body, large)
    get topic_path(topic)
    expect(response.body).to include(content_attachment_path(patch), attachment_path(log), "Patchset line changes")
    expect(response.body).not_to include(content_attachment_path(log))

    patch.update_column(:body, large)
    get topic_path(topic)
    expect(response.body).not_to include("Patchset line changes")
    expect(response.body).not_to include(content_attachment_path(patch))
    expect(message.inline_attachments.map(&:body)).to eq([ nil, nil ])

    get content_attachment_path(patch)
    expect(response.body).to include("too large to preview")
    get attachment_path(patch)
    expect(response.body.b).to eq(Base64.decode64(large))
  end

  it "sums eligible stored sizes per message and treats the direct frame separately" do
    files = create_list(:attachment, 4, message:)
    Attachment.where(id: files).update_all(body: "A" * 2.megabytes)
    extra = create(:attachment, :text_file, message:)
    extra.update_column(:body, nil)
    expect(message.inline_attachments.reload).not_to include(be_preview_excluded)
    extra.update_column(:body, Base64.strict_encode64("extra"))
    expect(message.inline_attachments.reload).to all(be_preview_excluded)
    get content_attachment_path(extra)
    expect(response.body).to include("extra")
  end

  it "names the same patchset as the download when dates tie" do
    require "zlib"
    create(:attachment, :patch_file, message:, file_name: "first.patch")
    other = create(:message, topic:, created_at: message.created_at)
    create(:attachment, :patch_file, message: other, file_name: "last.patch")
    ActiveRecord::Base.connection.execute("SET LOCAL enable_indexscan = off")

    get topic_path(topic)
    filename = response.body[/sidebar-patch-file[^>]*>(.*?)</m, 1]
    expect(filename).to eq("last.patch")
    get latest_patchset_topic_path(topic)
    expect(Zlib.gunzip(response.body)).to include(filename)
  end

  it "keeps attachment order after a row moves" do
    files = (1..6).map do |i|
      create(:attachment, :patch_file, message:, file_name: "v1-000#{i}.patch",
             body: Base64.strict_encode64("diff " + SecureRandom.bytes(1400)))
    end
    files.first.update_column(:body, Base64.strict_encode64("diff " + SecureRandom.bytes(1400)))
    get topic_path(topic)
    expect(response.body.scan(/<span class="filename">(.*?)</).flatten).to eq(files.map(&:file_name))
    expect(response.body[/sidebar-patch-file[^>]*>(.*?)</m, 1]).to eq(files.first.file_name)
    expect(message.attachment_metadata.ids).to eq(files.map(&:id))
  end

  it "excludes empty and missing files along with the rest of an oversized group" do
    files = create_list(:attachment, 5, message:, file_name: "data.bin", content_type: "application/octet-stream")
    Attachment.where(id: files).update_all(body: "A" * 2.megabytes)
    empty = create(:attachment, :patch_file, message:, body: "")
    missing = create(:attachment, :text_file, message:, body: nil)
    get topic_path(topic)
    expect(message.inline_attachments).to all(be_preview_excluded)
    expect(response.body).not_to include("Patchset line changes")
    [ empty, missing ].each do |file|
      expect(response.body).not_to include(content_attachment_path(file))
    end
  end

  it "keeps full message and attachment rows out of thread queries" do
    create(:attachment, :patch_file, message:)
    create(:message, topic:, reply_to: message)
    user = create(:user)
    sign_in_as(user)
    create(:note, topic:, message:, author: user)
    create(:outgoing_draft, topic:, reply_to_message: message, user:)
    queries = []
    capture = ->(event) { queries << event.payload[:sql] }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      get topic_path(topic)
      get message_batch_topic_path(topic, ids: message.id)
      get message_content_path(message)
      get patchsets_details_topic_path(topic)
    end
    expect(queries.grep(/"(messages|attachments)"\.(\*|"body"|"body_tsv")/)).to be_empty
  end
end
