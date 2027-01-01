require "rails_helper"

RSpec.describe Outgoing::EchoContent do
  let(:message) { create(:message, subject: "Re: Aw: [List] test", body: "x\r\n") }

  def file(name, type, bytes)
    create(:attachment, message: message, file_name: name, content_type: type, body: Base64.encode64(bytes))
  end

  def delivery(text: "x", subject: "[list] Test", files: [])
    parts = [ "Content-Type: text/plain; charset=utf-8\r\n\r\n#{text}" ]
    files.each do |name, type, bytes|
      parts << [ "Content-Type: #{type}", "Content-Disposition: attachment; filename=#{name}",
        "Content-Transfer-Encoding: base64", "", Base64.strict_encode64(bytes) ].join("\r\n")
    end
    raw = [ "Subject: #{subject}", "Content-Type: multipart/mixed; boundary=z", "", "--z",
            parts.join("\r\n--z\r\n"), "--z--", "" ].join("\r\n")
    Mail.new(raw)
  end

  def differences(mail)
    described_class.differences(described_class.legacy(message), described_class.from_mail(mail, MailParts.new(mail)))
  end

  it "counts Unicode characters after trimming and preserves original separators" do
    prefix = "\u00e9" * 78
    message.update!(body: "#{prefix} x ")
    expect(differences(delivery(text: "#{prefix}\nx"))).to eq([ :text ])
    message.update!(body: "#{prefix} xx \n\n  end ")
    wrapped = "#{prefix}\nxx\n\n  end"
    expect(differences(delivery(text: wrapped))).to be_empty
    [ wrapped.sub("\n\n", " \n"), wrapped.sub("  end", " end"), wrapped + " ", wrapped + "\nfooter" ].each do |body|
      expect(differences(delivery(text: body))).to eq([ :text ])
    end
    expect(differences(Mail.new(delivery(text: wrapped).raw_source.sub("text/plain", "text/html")))).to eq([ :text ])
  end

  it "rejects breaks beside whitespace and joins of original lines" do
    prefix = "x" * 81
    [ "  y", " \ty", "\t y", " \u00a0y", " \ny" ].each do |suffix|
      message.update!(body: prefix + suffix)
      expect(differences(delivery(text: prefix + suffix.sub(" ", "\n")))).to eq([ :text ])
    end
    message.update!(body: "#{prefix}\ny")
    expect(differences(delivery(text: "#{prefix} y"))).to eq([ :text ])
  end

  it "still checks every file when plain text wraps" do
    prefix = "x" * 81
    message.update!(body: "#{prefix} y")
    file("x.patch", "text/plain", "patch")
    compare = ->(bytes) { differences(delivery(text: "#{prefix}\ny", files: [ [ "x.patch", "text/plain", bytes ] ])) }
    expect(compare.call("patch")).to be_empty
    expect(compare.call("patch ")).to eq([ :files ])
  end

  it "compares short text, keeps spaces and tags and ignores only final newlines" do
    expect(differences(delivery(text: "x\n\r\n"))).to be_empty
    expect(differences(delivery(text: "x ", subject: "[list]  Test"))).to eq([ :subject, :text ])
    expect(differences(delivery(text: "x\nfooter", subject: "Test"))).to eq([ :subject, :text ])
    message.update!(body: "")
    expect(differences(delivery(text: ""))).to eq([ :text ])
  end

  it "does not accept an empty subject as proof of a rewrite" do
    message.update!(subject: "Re:")
    expect(differences(delivery(subject: ""))).to eq([ :subject ])
  end

  it "compares decoded text before falling back to a file" do
    message.update!(body: " \r\n")
    file("x.patch", "text/plain", "diff\r\n")
    mail = delivery(text: "", files: [ [ "x.patch", "text/plain", "diff\n" ] ])
    expect(MailParts.new(mail).archive_body).to eq("diff\n")
    expect(differences(mail)).to be_empty
    expect(differences(delivery(text: "diff\n", files: [ [ "x.patch", "text/plain", "diff\n" ] ]))).to eq([ :text ])
  end

  it "compares charset conversions, type, name, bytes and order, keeping binary CRLF" do
    file("a.txt", "text/plain; charset=iso-8859-1", "caf\xe9\r\n".b)
    file("b.bin", "application/octet-stream", "\x00\r\n")
    text = [ "a.txt", "Text/Plain; charset=UTF-8", "caf\u00e9\n" ]
    binary = [ "b.bin", "application/octet-stream", "\x00\r\n" ]
    expect(differences(delivery(files: [ text, binary ]))).to be_empty
    [
      [ binary, text ], [ text ], [ text, binary, binary ],
      [ [ "A.txt", text[1], text[2] ], binary ],
      [ [ "a.txt", "text/html", text[2] ], binary ],
      [ [ "a.txt", text[1], "caf\u00e9" ], binary ],
      [ text, [ "b.bin", binary[1], "\x00\n" ] ]
    ].each do |files|
      expect(differences(delivery(files: files))).to eq([ :files ])
    end
  end

  it "rejects lossy decoding even when Mail would return matching bytes" do
    file("a.txt", "text/plain", "x")
    mail = delivery(files: [ [ "a.txt", "text/plain; charset=unknown", "x" ] ])
    expect(differences(mail)).to eq([ :evidence ])
    mail = delivery(files: [ [ "a.txt", "text/plain", "x" ] ])
    raw = mail.raw_source.sub("eA==", "eA==!")
    expect(differences(Mail.new(raw))).to eq([ :evidence ])
    mail = delivery(files: [ [ "a.txt", "text/plain; charset=utf-8", "\x80".b ] ])
    expect(differences(mail)).to eq([ :evidence ])
  end

  it "cannot use excluded files, unknown encodings or missing evidence" do
    expect(differences(delivery(files: [ [ "sig", "application/pgp-signature", "x" ] ]))).to eq([ :evidence ])
    mail = delivery
    mail.parts.first.content_transfer_encoding = "unknown"
    expect(differences(mail)).to eq([ :evidence ])
    file("sig", "application/pgp-signature", "x")
    expect(described_class.legacy(message)).to be_nil
    expect(described_class.submitted(delivery.encoded, 1)).to be_nil
  end

  it "does not compare text after replacement of invalid bytes" do
    [ "", "Content-Type: text/plain\r\n" ].each do |type|
      mail = Mail.new("Subject: x\r\n#{type}\r\n\x80".b)
      expect(differences(mail)).to eq([ :evidence ])
    end
  end

  it "rejects broken encoded words and damaged subject and filename bytes" do
    [ "=?unknown-charset?B?eA==?=", "=?UTF-8?B?gA==?=", "=?UTF-8?Q?=80?=", "\x80".b ].each do |value|
      expect(differences(Mail.new("Subject: #{value}\r\n\r\nx".b))).to eq([ :evidence ])
      expect(differences(delivery(files: [ [ value, "text/plain", "x" ] ]))).to eq([ :evidence ])
    end
    expect(differences(delivery(subject: "=?UTF-8?B?W2xpc3RdIFRlc3Q=?="))).to be_empty
  end

  it "requires a valid base type even when Mail supplies a default" do
    file("a.txt", "text/plain", "x")
    [ "", "bogus" ].each do |type|
      expect(differences(delivery(files: [ [ "a.txt", type, "x" ] ]))).to eq([ :evidence ])
    end
  end

  it "checks the decoding of attachments inside attached mail" do
    inner = delivery(files: [ [ "a.txt", "text/plain", "x" ] ]).raw_source.sub("eA==", "eA==!")
    outer = delivery(files: [ [ "msg.eml", "message/rfc822", inner ] ])
    expect(differences(outer)).to eq([ :evidence ])
  end

  it "validates the bytes and charset of extended names before Mail scrubs them" do
    file("a.txt", "text/plain", "x")
    raw = delivery(files: [ [ "a.txt", "text/plain", "x" ] ]).raw_source
    [ "filename*=unknown''a.txt", "filename*=UTF-8''%80", "filename*0*=UTF-8''%80",
      "filename*0*=UTF-8''a; filename*1*=%fe", "name*=UTF-8''%80" ].each do |bad|
      expect(differences(Mail.new(raw.sub("filename=a.txt", bad)))).to eq([ :evidence ])
    end
    long = [ "filename*0*=UTF-8''a", *(1..10).map { |i| "filename*#{i}*=b" } ].join("; ")
    expect(MailParts.new(Mail.new(raw.sub("filename=a.txt", long)))).to be_valid_encodings
    good = "filename*0*=UTF-8''%61; filename*1*=.txt"
    expect(differences(Mail.new(raw.sub("filename=a.txt", good)))).to be_empty
  end

  it "requires a body selected by the archive for a rewrite" do
    raw = delivery.raw_source.sub("text/plain", "text/markdown")
    expect(differences(Mail.new(raw))).to eq([ :text ])
  end

  it "does not compare only the first body part" do
    raw = delivery.raw_source.sub("--z--", "--z\r\nContent-Type: text/plain\r\n\r\nfooter\r\n--z--")
    mail = Mail.new(raw)
    expect(MailParts.new(mail).archive_body.strip).to eq("x")
    expect(differences(mail)).to eq([ :text ])
  end
end
