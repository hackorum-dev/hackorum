require "rails_helper"

RSpec.describe EmailIngestor do
  let(:list) { create(:mailing_list) }

  it "salvages an address despite invalid bytes in its display name" do
    raw = list_mail(from: "T\xffst <a@example.com>".b).b
    expect(ingest(raw).sender.email).to eq("a@example.com")
  end

  it "stores each enclosing mail and the inner patch once" do
    inner = mixed([ "Content-Type: text/x-patch\r\nContent-Disposition: attachment; filename=x.patch\r\n\r\nIndex: src/x.c" ])
    3.times do |i|
      inner = mixed([ "Content-Type: message/rfc822\r\nContent-Disposition: attachment\r\n\r\n#{inner}" ], "outer#{i}")
    end
    msg = ingest(inner)
    expect(msg.attachments.order(:id).pluck(:file_name)).to eq(%w[attachment-1 attachment-2 attachment-3 x.patch])
    expect(msg.patch_submission_files.pluck(:path)).to eq([ "src/x.c" ])
  end

  it "charges gzip output across files and drops a cut line" do
    stub_const("PatchPathExtractor::MAX_BYTES", 24)
    parts = %w[one two].map do |name|
      bytes = Zlib.gzip("Index: src/#{name}.c\n")
      "Content-Type: application/gzip\r\nContent-Disposition: attachment; filename=#{name}.gz\r\nContent-Transfer-Encoding: base64\r\n\r\n#{Base64.strict_encode64(bytes)}"
    end
    expect(ingest(mixed(parts)).patch_submission_files.pluck(:path)).to eq([ "src/one.c" ])
  end

  def ingest(raw, trust_date: true)
    described_class.new.ingest_raw(raw, mailing_list: list, trust_date: trust_date)
  end

  def mixed(parts, boundary = "z")
    list_mail(headers: "MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=#{boundary}",
      body: "--#{boundary}\r\nContent-Type: text/plain\r\n\r\nHello\r\n--#{boundary}\r\n#{parts.join("\r\n--#{boundary}\r\n")}\r\n--#{boundary}--")
  end

  it "caps live dates before updating the topic" do
    msg = ingest(list_mail(date: "Fri, 1 Jan 2999 12:00:00 +0000"))
    expect(msg.topic.reload.last_message_at).to be_within(5.seconds).of(Time.current)
  end

  it "keeps raw text next to encoded words and an undecoded body" do
    raw = list_mail(headers: "Content-Transfer-Encoding: other", body: "payload")
    msg = ingest(raw.sub("Hello", "caf\u00e9 =?UTF-8?B?b2s=?=").b)
    expect(msg.subject).to eq("caf\u00e9 ok")
    expect(msg.body).to include("payload")
    expect(msg.import_log).to include("encoding")
  end

  it "keeps typeless and unnamed files and indexes once" do
    expect(PatchPathExtractor).to receive(:call).once.and_call_original
    msg = ingest(mixed([ "Content-Disposition: attachment; filename=\"caf\u00e9\"\r\n\r\nabc",
      "Content-Type: text/x-patch\r\nContent-Disposition: attachment\r\n\r\nIndex: src/test.c" ]).b)
    expect(msg.attachments.order(:id).pluck(:file_name)).to eq([ "caf\u00e9", "attachment-2" ])
    expect(msg.patch_submission_files.pluck(:path)).to eq([ "src/test.c" ])
  end

  it "rejects excess files before creating a topic" do
    part = "Content-Disposition: attachment\r\n\r\nx"
    expect { ingest(mixed([ part ] * 129)) }.to raise_error(ArgumentError)
    expect(Topic.count).to eq(0)
  end

  it "preserves long identifiers and deduplicates" do
    id = SecureRandom.hex(7000) + "@example.com"
    mail = list_mail(id: id)
    expect(ingest(mail).message_id).to eq(id)
    expect(ingest(mail)).to eq(Message.sole)
  end

  it "preserves the full body on search overflow" do
    body = (1..110000).map { |i| "word#{i}" }.join(" ")
    expect(ingest(list_mail(body: body)).reload.body.strip).to eq(body)
  end

  it "bounds path count and skips invalid paths" do
    text = "Index: src/a\0b\nIndex: src/#{'x' * 1024}\n" + (1..4100).map { |i| "Index: src/#{i}\n" }.join
    expect(PatchPathExtractor.paths_from_text(text)).to eq((1..4096).map { |i| "src/#{i}" })
  end

  it "stores single part forwarded patches" do
    single = list_mail(headers: "Content-Type: text/x-patch\r\nContent-Disposition: attachment; filename=x.patch", body: "Index: src/bin/a.c")
    msg = ingest(mixed([ "Content-Type: message/rfc822\r\nContent-Disposition: attachment\r\n\r\n#{single}" ]))
    expect(msg.attachments.order(:id).pluck(:file_name)).to eq(%w[attachment-1 x.patch])
  end

  it "repairs invalid filenames" do
    msg = ingest(mixed([ "Content-Disposition: attachment; filename=\"caf\xff.patch\"\r\n\r\nhello".b ]).b)
    expect(msg.attachments.pluck(:file_name)).to eq([ "caf\uFFFD.patch" ])
  end

  it "uses the first usable parsed mailbox" do
    expect(ingest(list_mail(from: "Last, First <abc@example.org>")).sender.email).to eq("abc@example.org")
    raw = list_mail(id: "other@example.com", from: "#{'x' * 320}@example.org, ok@example.org")
    expect(ingest(raw).sender.email).to eq("ok@example.org")
  end

  it "keeps UTF-8 bytes for unknown transfer encodings" do
    raw = list_mail(headers: "Content-Transfer-Encoding: other", body: "caf\u00e9").b
    expect(ingest(raw).body.strip).to eq("caf\u00e9")
  end

  it "keeps binary archive UTF-8" do
    Tempfile.create("mbox") do |f|
      f.write(list_mail(body: "caf\u00e9"))
      f.flush
      expect(MboxImport.new(list, []).run([ f.path ])).to be(true)
      expect(Message.sole.body.strip).to eq("caf\u00e9")
    end
  end

  it "bounds plain decoding" do
    msg = create(:message)
    create(:attachment, message: msg, file_name: "x.patch", body: Base64.encode64("Index: src/c.c\n" * 1024))
    stub_const("PatchPathExtractor::MAX_BYTES", 24)
    sizes = []
    allow(Base64).to receive(:decode64).and_wrap_original { |orig, input| orig.call(input).tap { |s| sizes << s.bytesize } }
    expect(PatchPathExtractor.call(msg)).to eq([ "src/c.c" ])
    expect(sizes.sum).to be <= 24
  end

  it "decodes mixed subject bytes" do
    raw = list_mail.sub("Subject: Hello", "Subject: =?UTF-8?B?Y2Fmw6k=?= \xff".b).b
    expect(ingest(raw).subject).to eq("caf\u00e9 \uFFFD")
  end

  it "keeps a bare sender with a broken comment" do
    raw = list_mail(from: "a@example.com (T\xffst)".b).b
    expect(ingest(raw).sender.email).to eq("a@example.com")
  end

  it "ignores parse errors before the selected mail" do
    allow(ListMail::IncomingMail).to receive(:new).and_wrap_original do |orig, raw|
      raise SystemStackError if raw.include?("bad-first@example.com")
      orig.call(raw)
    end
    Tempfile.create("mbox") do |f|
      f.binmode
      f.write("From a@example.com Mon Jan 1 00:00:00 2024\n" + list_mail(id: "bad-first@example.com"))
      f.write("\nFrom b@example.com Mon Jan 1 00:00:00 2024\n" + list_mail(id: "target@example.com"))
      f.flush
      expect(MboxImport.new(list, [], target: "target@example.com").run([ f.path ])).to be(true)
      expect(Message.sole.message_id).to eq("target@example.com")
    end
  end

  it "stops reading gzip at the path limit" do
    stub_const("PatchPathExtractor::MAX_PATHS", 2)
    stub_const("PatchPathExtractor::MAX_BYTES", 1024 * 1024)
    lines = (1..5000).map { |i| "Index: src/f#{i}.c\n" }.join
    msg = create(:message)
    create(:attachment, message: msg, file_name: "big.patch.gz", body: Base64.encode64(Zlib.gzip(lines)))
    bytes_read = 0
    allow_any_instance_of(Zlib::GzipReader).to receive(:readpartial).and_wrap_original do |orig, *args|
      orig.call(*args).tap { |chunk| bytes_read += chunk.bytesize }
    end
    expect(PatchPathExtractor.call(msg)).to eq(%w[src/f1.c src/f2.c])
    expect(bytes_read).to be <= 32768
  end

  it "repairs mixed filename bytes" do
    part = "Content-Disposition: attachment; filename=\"=?UTF-8?B?Y2Fmw6k=?= \xff.patch\"\r\n\r\nIndex: src/a.c".b
    expect(ingest(mixed([ part ]).b).attachments.sole.file_name).to eq("caf\u00e9 \uFFFD.patch")
  end

  it "decodes the archive sender fallback" do
    raw = list_mail(from: "=?UTF-8?B?Y2Fmw6k=?= \xff".b).b
    expect(EmailIngestor.new.ingest_raw(raw, mailing_list: list).sender.name).to eq("caf\u00e9 \uFFFD")
  end

  it "keeps a file with a raw 8-bit name" do
    [ "Content-Type: text/x-patch; name=\"caf\xe9.patch\"", "Content-Type: text/x-patch\r\nContent-Disposition: inline; filename=\"caf\xe9.patch\"" ].each_with_index do |h, i|
      msg = ingest(mixed([ "#{h}\r\n\r\nIndex: src/a.c".b ]).sub("<a@", "<a#{i}@"))
      expect(msg.attachments.pluck(:file_name)).to eq([ "caf\uFFFD.patch" ])
    end
  end

  it "imports a multipart mail without usable parts" do
    msg = ingest(list_mail(headers: "MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=zz", body: "Real text"))
    expect(msg.body).to be_present
  end

  it "keeps the stored date when the archive mail has none" do
    msg = ingest(list_mail)
    raw = list_mail.sub(/^Date: .*\r\n/, "")
    EmailIngestor.new.ingest_raw(raw, mailing_list: list, update_existing: [ :date ])
    expect(msg.reload.created_at).to eq(Time.utc(2026, 1, 2, 12))
  end

  it "keeps text attachments in a declared charset readable" do
    latin = "Content-Type: text/x-patch; charset=iso-8859-1\r\nContent-Disposition: attachment; filename=a.patch\r\n\r\ncaf\xe9".b
    expect(ingest(mixed([ latin ])).attachments.sole.decoded_body_utf8).to eq("caf\u00e9")
    utf16 = "Content-Type: text/x-patch; charset=utf-16le\r\nContent-Transfer-Encoding: base64\r\nContent-Disposition: attachment; filename=a.patch\r\n\r\n" +
      Base64.encode64("diff --git a/src/x.c b/src/x.c\n".encode("UTF-16LE").b)
    msg = ingest(mixed([ utf16 ]).sub("<a@", "<b@"))
    expect(msg.patch_submission_files.pluck(:path)).to eq([ "src/x.c" ])
  end

  it "mentions the usable recipients next to a broken one" do
    msg = ingest(list_mail(to: "One <one@example.org>, \"T\xffx\" <b@example.org>, c@example.org".b).b)
    expect(msg.mentions.map { |m| m.alias.email }).to include("one@example.org", "c@example.org")
  end

  it "accepts a quoted local part" do
    expect(ingest(list_mail(from: "\"a b\"@example.com")).sender.email).to eq("\"a b\"@example.com")
  end

  it "reports earlier failures when a later file is unreadable" do
    Tempfile.create("mbox") do |f|
      f.write("From a@example.com x\n" + list_mail(id: nil)); f.flush
      importer = MboxImport.new(list, [])
      expect { expect(importer.run([ f.path, "/nonexistent" ])).to be(false) }.to output(/message 1 failed/).to_stderr
    end
  end

  it "keeps the log fallback when updating an archive body" do
    msg = EmailIngestor.new.ingest_raw(list_mail, mailing_list: list)
    msg.update!(import_log: "earlier")
    mail = list_mail(headers: "Content-Transfer-Encoding: other", body: "replacement")
    EmailIngestor.new.ingest_raw(mail, mailing_list: list, update_existing: [ :body ])
    expect(msg.reload.body.strip).to eq("replacement")
    expect(msg.import_log).to include("earlier", "encoding")
  end
  it "removes NULs from From and To display names" do
    raw = list_mail(from: "Ab\0c <abc@example.org>".b, to: "Xy\0z <xyz@example.org>".b).b
    msg = ingest(raw)
    expect(msg.sender.email).to eq("abc@example.org")
    expect(msg.sender.name).to eq("Abc")
    expect(msg.mentions.sole.alias.email).to eq("xyz@example.org")
    expect(msg.mentions.sole.alias.name).to eq("Xyz")
  end

  it "removes NULs in mbox fallback From" do
    raw = list_mail(from: "Ab\0c".b).b
    msg = ingest(raw, trust_date: false)
    expect(msg.sender.name).to eq("Abc")
    expect(msg.sender.email).to eq("abc@unknown.user")
  end

  it "keeps inline attachments and filenames with unquoted 8-bit or UTF-8 Content-Disposition filename" do
    inline_raw = "Content-Type: text/x-patch\r\nContent-Disposition: inline; filename=caf\xe9.patch\r\n\r\nIndex: src/a.c".b
    msg1 = ingest(mixed([ inline_raw ]).b.sub("<a@", "<u1@"))
    expect(msg1.attachments.pluck(:file_name)).to eq([ "caf\uFFFD.patch" ])
    expect(msg1.patch_submission_files.pluck(:path)).to eq([ "src/a.c" ])

    att_raw = "Content-Disposition: attachment; filename=caf\xe9.patch\r\n\r\nIndex: src/b.c".b
    msg2 = ingest(mixed([ att_raw ]).b.sub("<a@", "<u2@"))
    expect(msg2.attachments.pluck(:file_name)).to eq([ "caf\uFFFD.patch" ])
    expect(msg2.patch_submission_files.pluck(:path)).to eq([ "src/b.c" ])

    att_utf8 = "Content-Disposition: attachment; filename=caf\u00e9.patch\r\n\r\nIndex: src/c.c".b
    msg3 = ingest(mixed([ att_utf8 ]).b.sub("<a@", "<u3@"))
    expect(msg3.attachments.pluck(:file_name)).to eq([ "caf\u00e9.patch" ])
    expect(msg3.patch_submission_files.pluck(:path)).to eq([ "src/c.c" ])
  end

  it "rejects a mailbox split by a NUL" do
    expect { ingest(list_mail(from: "a\0b@example.org")) }.to raise_error(ArgumentError, "invalid sender")
  end

  full = Zlib.gzip("Index: src/a.c\n" * 50)
  flip = ->(at) { full.dup.tap { |d| d.setbyte(at, d.getbyte(at) ^ 1) } }
  { "bad CRC" => flip[-8], "bad length" => flip[-1], "no footer" => full[0..-9], "cut footer" => full[0..-3] }.each do |name, data|
    it "imports a mail whose gzip patch has a #{name}" do
      msg = ingest(mixed([ "Content-Type: application/gzip\r\nContent-Transfer-Encoding: base64\r\n" \
        "Content-Disposition: attachment; filename=x.patch.gz\r\n\r\n#{Base64.strict_encode64(data)}",
        "Content-Disposition: attachment; filename=y.patch\r\n\r\nIndex: src/b.c" ]))
      expect(msg.attachments.count).to eq(2)
      expect(msg.patch_submission_files.pluck(:path)).to eq([ "src/b.c" ])
    end
  end

  it "keeps the text of an inner multipart without usable parts" do
    raw = mixed([ "Content-Type: text/x-patch\r\nContent-Disposition: attachment; filename=a.patch\r\n\r\nIndex: src/a.c" ])
    msg = ingest(raw.sub("text/plain", "multipart/alternative; boundary=q"))
    expect(msg.attachments.count).to eq(1)
    expect(msg.body).to include("Hello")
  end

  it "rolls back the losing topic and aliases when a cross-post wins the insert" do
    winner = ingest(list_mail)
    other = create(:mailing_list)
    allow(Message).to receive(:find_by_message_id).and_return(nil)
    raw = list_mail(from: "Another <another@example.org>")
    expect(described_class.new.ingest_raw(raw, mailing_list: other)).to eq(winner)
    expect(winner.mailing_lists.reload).to contain_exactly(list, other)
    expect(Topic.count).to eq(1)
    expect(Alias.exists?(email: "another@example.org")).to be(false)
  end

  { "empty" => "", "closed" => "--q--", "broken" => "iVBORw0KGgo" }.each do |name, body|
    it "prefers text after a #{name} multipart" do
      raw = mixed([ "Content-Type: text/plain\r\n\r\nReal text" ])
      raw.sub!("text/plain\r\n\r\nHello", "multipart/alternative; boundary=q\r\n\r\n#{body}")
      expect(ingest(raw).body).to include("Real text")
    end
  end

  it "prefers HTML to a broken multipart" do
    raw = mixed([ "Content-Type: text/html\r\n\r\n<p>Real text</p>" ])
    expect(ingest(raw.sub("text/plain", "multipart/related; boundary=q")).body).to include("Real text")
  end

  it "scans unterminated quoted parameters once" do
    part = "Content-Disposition: attachment; filename=\xe9#{'\\" ; filename = ' * 6000}\r\n\r\nx".b
    Timeout.timeout(5) { ingest(mixed([ part ]).b) }
  end

  [
    "Content-Type: text/plain\r\nContent-Disposition: attachment; filename=demo.patch",
    "Content-Type: text/plain; name=log.txt",
    "Content-Type: text/html\r\nContent-Disposition: attachment",
    "Content-Type: multipart/alternative; boundary=q\r\nContent-Disposition: attachment"
  ].each do |headers|
    it "prefers the HTML body to #{headers.inspect}" do
      raw = mixed([ "#{headers}\r\n\r\nFile", "Content-Type: text/html\r\n\r\n<p>Review notes</p>" ])
      msg = ingest(raw.sub("Hello\r\n--z", "\r\n--z"))
      expect(msg.attachments.count).to eq(1)
      expect(msg.body).to eq("Review notes")
    end
  end

  it "uses a text file as a last resort" do
    raw = mixed([ "Content-Type: text/plain\r\nContent-Disposition: attachment\r\n\r\nOnly text" ])
    msg = ingest(raw.sub("Hello\r\n--z", "\r\n--z"))
    expect(msg.attachments.sole.file_name).to eq("attachment-1")
    expect(msg.body.strip).to eq("Only text")
  end
end
