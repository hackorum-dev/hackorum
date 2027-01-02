require 'rails_helper'

RSpec.describe Outgoing::RecipientResolver do
  let(:list)   { create(:mailing_list, identifier: "pgsql-hackers", post_address: "real@list.example") }
  let(:topic)  { create(:topic, mailing_lists: [ list ]) }
  let(:author) { create(:alias, name: "Bob", email: "bob@x") }
  let(:parent) { create(:message, topic: topic, sender: author, mailing_lists: [ list ]) }
  let(:sender) { create(:alias, name: "Alice", email: "alice@x") }
  let(:draft)  {
    create(:outgoing_draft, topic: topic, reply_to_message: parent, sender_alias: sender)
  }

  def mention(email, name = "Noname")
    create(:mention, message: parent, alias: create(:alias, email: email, name: name))
  end

  context 'in production' do
    before { allow(Rails.env).to receive(:production?).and_return(true) }

    it 'puts the parent author in To and the list in Cc' do
      result = described_class.for(draft)
      expect(result.to).to eq([ 'Bob <bob@x>' ])
      expect(result.cc).to eq([ 'real@list.example' ])
      expect(result.skipped_lists).to eq([])
    end

    it 'uses the parent message list rather than the lowest-id list of a multi-list topic' do
      other = create(:mailing_list, identifier: "pgsql-bugs", post_address: "bugs@list.example")
      topic.mailing_lists << other
      parent.mailing_lists = [ other ]

      result = described_class.for(draft)
      expect(result.to).to eq([ 'Bob <bob@x>' ])
      expect(result.cc).to eq([ 'bugs@list.example' ])
    end

    it 'includes all postable lists of a cross-posted parent ordered by identifier' do
      bugs = create(:mailing_list, identifier: "pgsql-bugs", post_address: "bugs@list.example")
      topic.mailing_lists << bugs
      parent.mailing_lists = [ list, bugs ]
      mention('carol@x', 'Carol')

      result = described_class.for(draft)
      expect(result.to).to eq([ 'Bob <bob@x>' ])
      expect(result.cc).to eq([ 'bugs@list.example', 'real@list.example', 'Carol <carol@x>' ])
      expect(result.skipped_lists).to eq([])
    end

    it 'moves the first postable list by identifier into To when replying to self on a cross-posted parent' do
      bugs = create(:mailing_list, identifier: "pgsql-bugs", post_address: "bugs@list.example")
      topic.mailing_lists << bugs
      parent.mailing_lists = [ list, bugs ]
      parent.update!(sender: sender)
      mention('carol@x', 'Carol')

      result = described_class.for(draft)
      expect(result.to).to eq([ 'bugs@list.example' ])
      expect(result.cc).to eq([ 'real@list.example', 'Carol <carol@x>' ])
    end

    it 'skips parent lists without post_address and returns them in skipped_lists ordered by identifier' do
      docs = create(:mailing_list, identifier: "pgsql-docs", post_address: nil)
      general = create(:mailing_list, identifier: "pgsql-general", post_address: "")
      topic.mailing_lists << [ docs, general ]
      parent.mailing_lists = [ general, list, docs ]

      result = described_class.for(draft)
      expect(result.to).to eq([ 'Bob <bob@x>' ])
      expect(result.cc).to eq([ 'real@list.example' ])
      expect(result.skipped_lists).to eq([ docs, general ])
    end

    it 'adds parent participants to Cc after the list' do
      mention('carol@x', 'Carol')
      result = described_class.for(draft)
      expect(result.cc).to eq([ 'real@list.example', 'Carol <carol@x>' ])
    end

    it 'uses the plain email when the participant name is Noname' do
      mention('dave@x')
      expect(described_class.for(draft).cc).to include('dave@x')
    end

    it 'falls back to the raw email when the address does not parse with a display name' do
      mention('bob at example dot com', 'Weird')
      expect(described_class.for(draft).cc).to include('bob at example dot com')
    end

    it 'excludes the sending alias from recipients' do
      create(:mention, message: parent, alias: sender)
      result = described_class.for(draft)
      expect(result.all.join).not_to include('alice@x')
    end

    it 'dedups addresses case-insensitively' do
      mention('BOB@X', 'Bobby')
      mention('carol@x', 'Carol')
      mention('CAROL@x', 'Caroline')
      result = described_class.for(draft)
      expect(result.to).to eq([ 'Bob <bob@x>' ])
      expect(result.cc).to eq([ 'real@list.example', 'Carol <carol@x>' ])
    end

    it 'drops fabricated unknown.user addresses' do
      mention('ghost@unknown.user', 'Ghost')
      expect(described_class.for(draft).all.join).not_to include('unknown.user')
    end

    it 'moves the list into To when replying to your own message' do
      parent.update!(sender: sender)
      mention('carol@x', 'Carol')
      result = described_class.for(draft)
      expect(result.to).to eq([ 'real@list.example' ])
      expect(result.cc).to eq([ 'Carol <carol@x>' ])
    end

    it 'moves the list into To when the parent sender address is fabricated' do
      parent.update!(sender: create(:alias, name: 'Ghost', email: 'ghost@unknown.user'))
      result = described_class.for(draft)
      expect(result.to).to eq([ 'real@list.example' ])
    end

    it 'raises MissingPostAddressError when parent list post_address is blank even if topic has a postable list' do
      readonly_list = create(:mailing_list, identifier: "pgsql-general", post_address: nil)
      topic.mailing_lists << readonly_list
      parent.mailing_lists = [ readonly_list ]
      expect { described_class.for(draft) }
        .to raise_error(Outgoing::RecipientResolver::MissingPostAddressError)
    end

    it 'raises MissingPostAddressError when parent has no mailing list even if topic has one' do
      parent.mailing_lists.clear
      expect { described_class.for(draft) }
        .to raise_error(Outgoing::RecipientResolver::MissingPostAddressError)
    end

    it 'raises PendingParentError when parent message is pending without falling back to topic lists' do
      parent.mailing_lists.clear
      parent.update!(state: Message::STATE_PENDING, sent_to_address: 'secret-pending@list.example')
      expect { described_class.for(draft) }
        .to raise_error(Outgoing::RecipientResolver::PendingParentError)
    end

    it 'raises EmptyRecipientsError when nothing remains after exclusions' do
      list.update!(post_address: sender.email)
      parent.update!(sender: sender)
      expect { described_class.for(draft) }
        .to raise_error(Outgoing::RecipientResolver::EmptyRecipientsError)
    end

    it 'keeps the same recipient digest when attaching a list leaves resolved To and Cc unchanged' do
      before_digest = described_class.for(draft).digest
      readonly_list = create(:mailing_list, identifier: "pgsql-docs", post_address: nil)
      parent.mailing_lists << readonly_list
      after_result = described_class.for(draft)
      expect(after_result.digest).to eq(before_digest)
      expect(after_result.skipped_lists).to eq([ readonly_list ])
    end
  end

  context 'in development' do
    it 'returns only the parsed mailbox in To with empty Cc' do
      [
        [ 'test@example.com', 'test@example.com' ],
        [ 'Dev User <test@example.com>', 'test@example.com' ],
        [ '"Doe, Jane" <jane@example.com>', 'jane@example.com' ]
      ].each do |value, expected|
        with_env('HACKORUM_DEV_REPLY_TO' => value) do
          result = described_class.for(draft)
          expect(result.to).to eq([ expected ])
          expect(result.cc).to eq([])
        end
      end
    end

    it 'raises MissingDevOverrideError when override is blank, malformed, quoted, or has multiple/empty elements' do
      [ nil, "", "   ", "not an email", "alice@", "@example.com", "a@b.com, b@c.com",
        "Group: a@b.com;", "a@b.com\nBcc: evil@c.com", "alice",
        "dev@example..org", "dev..box@example.org", ".dev@example.org",
        "dev.@example.org", "dev@.example.org", "dev@example.org.",
        "\"real\"@list.example", "Dev <\"real\"@list.example>",
        "dev@example.org,", ",dev@example.org", "Dev <dev@example.org>,", ", Dev <dev@example.org>",
        "dev @example.org", "Dev <dev @example.org>", "dev@example.org (comment)" ].each do |value|
        with_env('HACKORUM_DEV_REPLY_TO' => value) do
          expect { described_class.for(draft) }
            .to raise_error(Outgoing::RecipientResolver::MissingDevOverrideError), "expected refusal for #{value.inspect}"
        end
      end
    end

    it 'raises RealListAddressInDevError when override matches post_address, email, or alternate_emails' do
      list_no_email = create(:mailing_list, email: nil, post_address: "onlypost@list.example",
                             alternate_emails: [ "alt-only@list.example" ])
      list_with_email = create(:mailing_list, email: "main@list.example", post_address: nil,
                               alternate_emails: [ "alt@list.example" ])
      expect(list_no_email.email).to be_nil
      expect(list_with_email.post_address).to be_nil

      [ "REAL@list.example", "List <real@list.example>", "MAIN@list.example",
        "ALT@list.example", "ONLYPOST@list.example", "ALT-ONLY@list.example" ].each do |value|
        with_env('HACKORUM_DEV_REPLY_TO' => value) do
          expect { described_class.for(draft) }
            .to raise_error(Outgoing::RecipientResolver::RealListAddressInDevError), "expected refusal for #{value.inspect}"
        end
      end
    end

    it 'returns the override even when the list has no post_address' do
      list.update!(post_address: nil)
      with_env('HACKORUM_DEV_REPLY_TO' => 'test@example.com') do
        expect(described_class.for(draft).to).to eq([ 'test@example.com' ])
      end
    end
  end

  context 'in staging (production env)' do
    before { allow(Rails.env).to receive(:production?).and_return(true) }

    it 'uses the dev override instead of the real list' do
      with_env('HACKORUM_ENV' => 'staging', 'HACKORUM_DEV_REPLY_TO' => 'test@example.com') do
        result = described_class.for(draft)
        expect(result.to).to eq([ 'test@example.com' ])
        expect(result.cc).to eq([])
      end
    end

    it 'fails closed when the override is missing' do
      with_env('HACKORUM_ENV' => 'staging', 'HACKORUM_DEV_REPLY_TO' => nil) do
        expect { described_class.for(draft) }
          .to raise_error(Outgoing::RecipientResolver::MissingDevOverrideError)
      end
    end
  end
end
