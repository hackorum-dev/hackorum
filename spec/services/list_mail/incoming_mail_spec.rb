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
