# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Imap::Client, type: :service do
  let(:imap_double) { instance_double(Net::IMAP) }

  before do
    allow(Net::IMAP).to receive(:new).and_return(imap_double)
    allow(imap_double).to receive(:login)
    allow(imap_double).to receive(:select)
  end

  it 'connects and selects configured label' do
    client = described_class.new(username: 'u', password: 'p', mailbox: 'list-mail')
    expect(imap_double).to receive(:select).with('list-mail')
    client.connect!
    expect(client.connected?).to be true
    expect(client.selected_mailbox).to eq('list-mail')
  end

  it 'skips over empty uid windows' do
    client = described_class.new(username: 'u', password: 'p', mailbox: 'list-mail')
    client.connect!
    allow(imap_double).to receive(:uid_fetch).with("*", [ "UID" ]).and_return([ double('Data', attr: { 'UID' => 950 }) ])
    allow(imap_double).to receive(:uid_fetch).with("1:200", [ "UID" ]).and_return(nil)
    allow(imap_double).to receive(:uid_fetch).with("201:400", [ "UID" ]).and_return([])
    allow(imap_double).to receive(:uid_fetch).with("401:600", [ "UID" ]).and_return([ double('Data', attr: { 'UID' => 450 }) ])

    expect(client.uids_after(0, batch_size: 200)).to eq([ 450 ])
  end

  it 'runs an idle cycle and yields responses when activity occurs' do
    client = described_class.new(username: 'u', password: 'p', mailbox: 'list-mail')
    client.connect!
    # Simulate Net::IMAP#idle with yielding one response
    allow(imap_double).to receive(:respond_to?).with(:idle).and_return(true)
    allow(imap_double).to receive(:idle_done)
    allow(Thread).to receive(:new).and_wrap_original do |m, *args, &blk|
      blk.call
      double('Thread', join: true)
    end
    yielded = []
    expect(imap_double).to receive(:idle) do |timeout, &blk|
      blk.call(Net::IMAP::UntaggedResponse.new('EXISTS', 1, nil))
    end
    result = client.idle_once(timeout: 1) { |resp| yielded << resp }
    expect(result).to eq(:activity)
    expect(yielded.size).to eq(1)
  end

  it "ignores unsolicited flags and UIDs outside the requested window" do
    client = described_class.new(mailbox: "INBOX").connect!
    flags = Net::IMAP::FetchData.new(1, { "FLAGS" => [ :Seen ] })
    older = Net::IMAP::FetchData.new(2, { "UID" => 5 })
    current = Net::IMAP::FetchData.new(3, { "UID" => 101 })
    allow(imap_double).to receive(:uid_fetch).and_return([ flags, older, current, current ])
    expect(client.uids_after(100)).to eq([ 101 ])
  end

  describe 'folders' do
    let(:client) { described_class.new(username: 'u', password: 'p', mailbox: 'INBOX').connect! }

    it 'reads the number of mails now and of all time, nil without the folder' do
      allow(imap_double).to receive(:list).with('', 'Refused').and_return([ double ], [])
      allow(imap_double).to receive(:status).with('Refused', %w[MESSAGES UIDNEXT]).and_return({ 'MESSAGES' => 2, 'UIDNEXT' => 6 })
      expect(client.folder_status('Refused')).to eq(count: 2, total: 5)
      expect(client.folder_status('Refused')).to be_nil
    end

    it 'creates a missing folder before it moves a mail' do
      allow(imap_double).to receive(:list).with('', 'Refused').and_return([], [ double ])
      expect(imap_double).to receive(:create).with('Refused').once.ordered
      parser = Net::IMAP::ResponseParser.new
      tagged = parser.parse("A1 OK [COPYUID 8 7 11] moved\r\n")
      ok = parser.parse("A2 OK done\r\n")
      allow(imap_double).to receive(:clear_responses).with("COPYUID").and_return([].freeze, [].freeze, [], [ tagged.data.code.data ], [], [])
      expect(imap_double).to receive(:uid_move).with(7, 'Refused').exactly(3).times.and_return(tagged, ok, ok)
      2.times { expect(client.move(7, 'Refused')).to be(true) }
      expect(client.move(7, 'Refused')).to be(false)
    end
  end
end
