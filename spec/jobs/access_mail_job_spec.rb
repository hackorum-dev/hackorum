require "rails_helper"

RSpec.describe AccessMailJob do
  include ActiveJob::TestHelper

  let!(:mail) { AccessMail.create!(recipient: "me@example.com", subject: "Your Hackorum account: password set", body: "The text\n") }

  before { ActionMailer::Base.deliveries.clear }

  it "sends the saved text and deletes it" do
    described_class.perform_now(mail.id)
    described_class.perform_now(mail.id)

    sent = ActionMailer::Base.deliveries
    expect(sent.map { |m| [ m.to, m.subject, m.body.decoded ] }).to eq([ [ [ "me@example.com" ], mail.subject, "The text\n" ] ])
    expect(sent.first.mime_type).to eq("text/plain")
    expect(AccessMail.count).to eq(0)
  end

  def log_everything
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log, level: :debug)
    [ ActiveJob::Base, ActionMailer::Base, ActiveRecord::Base, Rails ].each { |owner| allow(owner).to receive(:logger).and_return(logger) }
    log
  end

  it "does not log the address when it is saved and sent", :aggregate_failures do
    log = log_everything
    described_class.perform_now(AccessMail.create!(recipient: "other@example.com", subject: "Changed", body: "The text\n").id)

    expect(ActionMailer::Base.deliveries.last.to).to eq([ "other@example.com" ])
    expect(log.string).to include('INSERT INTO "access_mails"')
    expect(log.string).not_to include("other@example.com")
  end

  it "tries it again, gives up after the last attempt and does not log the address", :aggregate_failures do
    log = log_everything
    allow_any_instance_of(Mail::TestMailer).to receive(:deliver!).and_raise(Net::SMTPFatalError, "550 <me@example.com> unknown")

    clear_enqueued_jobs
    perform_enqueued_jobs(only: described_class) { described_class.perform_later(mail.id) }

    expect(performed_jobs.size).to eq(6)
    expect(AccessMail.count).to eq(0)
    expect(log.string).to include("Net::SMTPFatalError")
    expect(log.string).not_to include("me@example.com")
  end

  it "keeps the text until the next attempt" do
    allow_any_instance_of(Mail::Message).to receive(:deliver).and_raise(Net::ReadTimeout)
    expect { described_class.perform_now(mail.id) }.to have_enqueued_job(described_class).with(mail.id)
    expect(AccessMail.count).to eq(1)
  end
end
