# frozen_string_literal: true

require "rails_helper"

RSpec.describe ListMail::IncomingMail do
  it "has no Message-ID if the one that the mail gem reads is empty" do
    many = "X-Test: 1\r\n" * 1000
    [ nil, "Message-ID:  ", "Message-ID: <x@example.com>\r\nMessage-ID:", "Message-ID:\r\n#{many}Message-ID: <x@example.com>" ].each do |headers|
      expect(described_class.new(list_mail(id: nil, headers: headers)).message_id).to be_nil
    end
    expect(described_class.new(list_mail(id: nil, headers: "message-id : <x@example.com>")).message_id).to eq("x@example.com")
  end

  it "checks the original local date, time and optional weekday before converting to UTC" do
    sent = Time.utc(2026, 12, 29, 21, 1)
    [ "Wed, 30 Dec 2026 00:01:00 +0300", "30 Dec 2026 00:01 +0300" ].each do |date|
      expect(described_class.new(list_mail(date: date)).within_send_window?(sent)).to be(true)
    end
    [ "Tue, 30 Dec 2026 00:01:00 +0300", "Tue, 29 Dec 2026 24:00:00 +0300" ].each do |date|
      expect(described_class.new(list_mail(date: date)).within_send_window?(sent)).to be(false)
    end
  end

  it "reads the headers that the mail gem reads" do
    parts = [ "From: a@example.com", "From: b@example.com", "X-Test: \xFF".b, "Subject: x", " y", "\tz", "\r\n", "\r\n", "\n", "\r" ]
    random = Random.new(1)
    2000.times do
      raw = Array.new(random.rand(2..12)) { parts.sample(random: random).b }.join
      from = Mail.new(raw).header.fields.reverse.find { |field| field.name == "From" }
      expect(described_class.new(raw).headers("From").last).to eq(from && from.unparsed_value.b.gsub(/\r?\n/, "").strip.force_encoding("UTF-8").scrub), raw.inspect
    end
  end
end
