# frozen_string_literal: true

require "rails_helper"

RSpec.describe ListMail::Check do
  let!(:hackers) { create(:mailing_list, identifier: "pgsql-hackers", email: "pgsql-hackers@lists.postgresql.org", alternate_emails: [ "pgsql-hackers@postgresql.org" ]) }
  let!(:bugs) { create(:mailing_list, identifier: "pgsql-bugs", email: "pgsql-bugs@lists.postgresql.org") }
  let(:check) { list_mail_check }

  def inbox(raw) = check.inbox(ListMail::IncomingMail.new(raw))
  def junk(raw) = check.junk(ListMail::IncomingMail.new(raw))

  describe "configuration" do
    it "wants an explicit mode, and a key to enforce" do
      [ nil, "", "on" ].each do |mode|
        expect { described_class.from_env({ "LIST_MAIL_CHECK" => mode, "LIST_MARK_KEY" => "k" }) }.to raise_error(ListMail::ConfigError)
      end
      expect { described_class.from_env({ "LIST_MAIL_CHECK" => "enforce", "LIST_MARK_KEY" => "" }) }.to raise_error(ListMail::ConfigError)
      expect(described_class.from_env({ "LIST_MAIL_CHECK" => "log" })).not_to be_enforce
      expect(described_class.from_env({ "LIST_MAIL_CHECK" => "enforce", "LIST_MARK_KEY" => "k" })).to be_enforce
    end
  end

  describe "mail with a mark" do
    it "takes the list from the mark, not from To" do
      verdict = inbox(list_mail(list: "pgsql-bugs", mark: true))
      expect(verdict).to have_attributes(action: :import, lists: [ bugs ], trusted_author: true)
    end

    it "skips a list that is not imported, also if To has one that is" do
      expect(inbox(list_mail(list: "pgsql-novice", mark: true))).to have_attributes(action: :skip, reason: "other_list")
    end

    it "accepts the previous key and one good mark between bad ones" do
      other = described_class.new(mode: "enforce", keys: [ "new", ListMailHelper::LIST_MARK_KEY ])
      raw = list_mail(mark: "v1; from=x; dkim=; mac=00", headers: "X-Hackorum-List-Mark: #{list_mark}\r\nx-hackorum-list-mark : junk")
      expect(other.inbox(ListMail::IncomingMail.new(raw)).action).to eq(:import)
    end

    it "refuses a mark with a wrong key, for another mail or with changed fields" do
      raw = list_mail(mark: list_mark(id: "b@example.com"))
      expect(inbox(raw)).to have_attributes(action: :refuse, reason: "bad_mark")
      expect(inbox(list_mail(mark: list_mark(key: "b" * 64))).action).to eq(:refuse)
      expect(inbox(list_mail(mark: list_mark.sub("dkim=example.com", "dkim=example.org"))).action).to eq(:refuse)
      expect(inbox(list_mail(mark: list_mark.sub("pgsql-hackers", "pgsql-bugs"))).action).to eq(:refuse)
    end

    it "never accepts one without a Message-ID" do
      expect(inbox(list_mail(id: nil, mark: list_mark(id: ""))).action).to eq(:refuse)
      expect(inbox(list_mail(id: nil, mark: list_mark(id: "undef"))).action).to eq(:refuse)
      expect(inbox(list_mail(id: "undef", mark: list_mark(id: "undef"))).action).to eq(:refuse)
    end

    it "finds none in the body" do
      expect(inbox(list_mail(body: "X-Hackorum-List-Mark: #{list_mark}")).action).to eq(:refuse)
    end
  end

  describe "mail without a mark" do
    it "refuses mail that claims a list by its envelope, To or Cc" do
      expect(inbox(list_mail(to: "me@example.com"))).to have_attributes(action: :refuse, reason: "no_mark", lists: [ hackers ])
      expect(inbox(list_mail(return_path: "x@example.com")).action).to eq(:refuse)
      expect(inbox(list_mail(return_path: "x@example.com", to: "me@example.com", headers: "Cc: PGSQL-Hackers@postgresql.org")).action).to eq(:refuse)
    end

    it "reads every To and Cc" do
      raw = list_mail(return_path: "x@example.com", to: "me@example.com",
                      headers: "To: a@example.com, Hackers <pgsql-hackers@lists.postgresql.org>\r\nCc: \xFF <broken\r\nCc: pgsql-bugs@lists.postgresql.org\r\nCc: b@example.com")
      expect(inbox(raw.b)).to have_attributes(action: :refuse, lists: contain_exactly(hackers, bugs))
    end

    it "reads only the Return-Path of our own server" do
      raw = list_mail(return_path: "x@example.com", to: "me@example.com", headers: "Return-Path: <pgsql-hackers-owner+M1-2@lists.postgresql.org>")
      expect(inbox(raw)).to have_attributes(action: :skip, reason: "no_list")
    end

    it "falls back to To if the envelope is from a list that is not imported" do
      expect(inbox(list_mail(list: "pgsql-novice"))).to have_attributes(action: :refuse, lists: [ hackers ])
      expect(inbox(list_mail(list: "pgsql-novice", to: "me@example.com")).action).to eq(:skip)
    end

    it "does not take notices of the list server as a delivery" do
      raw = list_mail(return_path: "pgsql-hackers-owner@lists.postgresql.org", to: "receiver@hackorum.test")
      expect(inbox(raw)).to have_attributes(action: :skip, reason: "no_list")
    end

    it "leaves mail that is already in the archive alone, unless a list is missing or it is pending" do
      message = create(:message, message_id: "a@example.com")
      message.mailing_lists << hackers
      expect(inbox(list_mail(return_path: "x@example.com"))).to have_attributes(action: :skip, reason: "archived")
      expect(inbox(list_mail)).to have_attributes(action: :skip, reason: "archived_delivery")
      expect(inbox(list_mail(list: "pgsql-bugs")).action).to eq(:refuse)
      message.update_columns(state: Message::STATE_PENDING)
      expect(inbox(list_mail).action).to eq(:refuse)
    end
  end

  describe "junk" do
    it "leaves mail marked for another list even if Return-Path and To name ours" do
      raw = list_mail(mark: list_mark(list: "pgsql-novice"))
      expect(junk(raw)).to have_attributes(action: :skip, reason: "other_list", lists: [])
    end

    it "moves marked mail of our lists, refuses other deliveries of our lists and leaves the rest" do
      expect(junk(list_mail(mark: true)).action).to eq(:move)
      expect(junk(list_mail).action).to eq(:refuse)
      expect(junk(list_mail(return_path: "x@example.com")).action).to eq(:skip)
      expect(junk(list_mail(list: "pgsql-novice")).action).to eq(:skip)
    end
  end

  describe "author" do
    def trusted?(from, dkim, **) = inbox(list_mail(mark: true, from: from, dkim: dkim, **)).trusted_author

    it "trusts a signature of the domain or a parent domain" do
      expect(trusted?("a@example.com", "other.org,example.com")).to be(true)
      expect(trusted?("a@mail.Example.com", "example.com")).to be(true)
      expect(trusted?("a@example.com", "mail.example.com")).to be(false)
      expect(trusted?("a@badexample.com", "example.com")).to be(false)
      expect(trusted?("a@example.com", "")).to be(false)
    end

    it "trusts the Google Workspace name for domains with two labels" do
      expect(trusted?("a@my-example.com", "my-example-com.20230601.gappssmtp.com")).to be(true)
      expect(trusted?("a@my.example.com", "my-example-com.20230601.gappssmtp.com")).to be(false)
      expect(trusted?("a@example.com", "example-com.gappssmtp.com")).to be(false)
      expect(trusted?("a@example.com", "example-com.20230601.gappssmtp.com.evil.org")).to be(false)
    end

    it "trusts nobody with more than one From" do
      expect(trusted?("a@example.com, b@example.com", "example.com")).to be(false)
      expect(trusted?("a@example.com", "example.com", headers: "From: b@example.com")).to be(false)
      expect(trusted?("a@example.com", "example.com", headers: "from : b@example.com")).to be(false)
      expect(trusted?("a@example.com", "example.com", headers: "X-Test: 1\rFrom: b@example.com")).to be(false)
    end

    it "trusts nobody if a lone CR could end a line of the headers, but does not mind one in the body" do
      [ "X-Test: 1\r2", "X-Test: 1\r", "X-Test: 1\r\n\rX-Other: 1" ].each do |headers|
        expect(inbox(list_mail(mark: true, headers: headers))).to have_attributes(action: :import, trusted_author: false)
      end
      expect(trusted?("a@example.com", "example.com", body: "a\rb")).to be(true)
    end

    it "trusts nobody without an address" do
      expect(trusted?("nobody", "example.com")).to be(false)
    end
  end
end
