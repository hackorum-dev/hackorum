# frozen_string_literal: true

require "rails_helper"

RSpec.describe "script/mbox_import.rb" do
  let!(:list) { create(:mailing_list, identifier: "pgsql-hackers", email: "pgsql-hackers@lists.postgresql.org") }
  let(:user) { create(:user) }

  before { create(:alias, user: user, name: "Test", email: "test@example.com") }

  def import(*mails, single: false, updates: [])
    Tempfile.create("mbox") do |f|
      mails.each { |raw| f.write("From pgsql-hackers-owner+archive@lists.postgresql.org Fri Jan  2 12:00:00 2026\n", raw.delete("\r"), "\n") }
      f.flush
      saved = ARGV.dup
      ARGV.replace([ "--list", "pgsql-hackers", *updates, f.path ])
      ARGV << "a@example.com" if single
      script = single ? "mbox_single_import.rb" : "mbox_import.rb"
      with_env("LIST_MAIL_CHECK" => "enforce", "LIST_MARK_KEY" => nil) do
        expect { load Rails.root.join("script", script).to_s, true }.to output.to_stdout
      end
    ensure
      ARGV.replace(saved)
    end
  end

  it "continues after an invalid mail and exits with failure" do
    expect { import(list_mail(id: nil), list_mail) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(Message.sole.message_id).to eq("a@example.com")
  end

  [ true, false ].each do |single|
    it "reports a pending id without updating it (single=#{single})" do
      pending = create(:message, message_id: "<a@example.com>", state: "pending")
      expect {
        expect {
          import(list_mail, list_mail(id: "b@example.com"), single: single,
                 updates: %w[--update-body --update-date --update-reply-to-message-id])
        }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
      }.to output(/message 1 failed/).to_stderr
      expect(pending.reload).to be_pending
      expect(pending.mailing_lists).to be_empty
      expect(Message.exists?(message_id: "b@example.com")).to eq(!single)
    end
  end

  def fetch_mail(raw)
    imap = FakeImap.new
    imap.deliver("INBOX", raw)
    allow(AdvisoryLock).to receive(:with_lock).and_yield
    ImapIdleRunner.new(client: imap, label: "INBOX", check: list_mail_check).run(max_cycles: 0)
  end

  it "trusts the file: no mark, no signature, also after the worker refused the mail" do
    fetch_mail(list_mail)
    expect(Message.count).to eq(0)
    import(list_mail)
    expect(Message.first).to have_attributes(message_id: "a@example.com", mailing_lists: [ list ])
    expect(TopicStar.where(user: user, topic: Message.first.topic)).to exist
  end

  it "adds no star to a mail that the worker imported without trust in its author" do
    fetch_mail(list_mail(mark: true, dkim: ""))
    expect { import(list_mail) }.not_to change(Message, :count).from(1)
    expect(TopicStar.count).to eq(0)
  end
end
