require "rails_helper"
require "rake"

RSpec.describe "mail:refused and mail:accept" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
  end

  let!(:list) { create(:mailing_list, identifier: "pgsql-hackers", email: "pgsql-hackers@lists.postgresql.org") }
  let(:imap) { FakeImap.new }

  before do
    allow(Imap::Client).to receive(:new).and_return(imap)
    %w[mail:refused mail:accept].each { |name| Rake::Task[name].reenable }
  end

  def accept(env)
    Rake::Task["mail:accept"].reenable
    with_env(env) { Rake::Task["mail:accept"].invoke }
  end

  it "lists and accepts a mail" do
    imap.deliver("Refused", list_mail)
    expect { Rake::Task["mail:refused"].invoke }.to output(/^1 \| 2026-01-02T00:00:00Z \| pgsql-hackers-owner\+M12-3456@lists.postgresql.org \| - \| Test <test@example.com> \| Hello$/).to_stdout
    expect { accept("MAIL_UID" => "1", "LIST" => "pgsql-hackers") }.to output(/imported a@example.com into pgsql-hackers/).to_stdout
    expect(imap.mails("Accepted").size).to eq(1)
  end

  it "keeps the original in Refused on a pending id" do
    pending = create(:message, message_id: "<a@example.com>", state: "pending")
    imap.deliver("Refused", list_mail(mark: true))
    expect {
      expect { accept("MAIL_UID" => "1", "LIST" => "pgsql-hackers") }.to raise_error(SystemExit)
    }.to output(/not imported/).to_stderr
    expect(imap.mails("Refused").size).to eq(1)
    expect(pending.reload).to be_pending
    expect(pending.mailing_lists).to be_empty
  end

  it "fails with the reason" do
    imap.deliver("Refused", list_mail(id: nil))
    [ [ { "MAIL_UID" => "1x", "LIST" => "pgsql-hackers" }, /MAIL_UID/ ],
      [ { "MAIL_UID" => "1", "LIST" => "nope" }, /LIST has to be one of pgsql-hackers/ ],
      [ { "MAIL_UID" => "9", "LIST" => "pgsql-hackers" }, /no mail 9/ ],
      [ { "MAIL_UID" => "1", "LIST" => "pgsql-hackers" }, /no Message-ID/ ] ].each do |env, reason|
      expect { expect { accept(env) }.to raise_error(SystemExit) }.to output(reason).to_stderr
    end
  end
end
