require "rails_helper"

RSpec.describe EmailIngestor do
  def raw_mail(id:, from: "sender@example.com", subject: "Test Subject", in_reply_to: nil, references: nil,
               date: Time.current, headers: nil, body: "This is the email body.")
    lines = [ "From: #{from}", "To: list@example.com", "Subject: #{subject}", "Message-ID: <#{id}>" ]
    lines << "In-Reply-To: #{in_reply_to}" if in_reply_to
    lines << "References: #{references}" if references
    lines << "Date: #{date.respond_to?(:rfc2822) ? date.rfc2822 : date}" if date
    lines << headers if headers
    "#{lines.join("\n")}\n\n#{body}\n"
  end

  def multipart(kind = "mixed") = "MIME-Version: 1.0\nContent-Type: multipart/#{kind}; boundary=\"b\""

  describe "default alias" do
    let(:person) { create(:person) }

    def offer(name, count: 0) = described_class.new.send(:update_default_alias_for_person, create(:alias, person: person, name: name, sender_count: count))

    it "replaces a bare address or Noname by a real name, never the other way" do
      address = create(:alias, person: person, name: "x@example.com", sender_count: 40)
      person.update!(default_alias: address)
      offer("Noname", count: 90)
      expect(person.reload.default_alias).to eq(address)
      offer("Real Name")
      expect(person.reload.default_alias.name).to eq("Real Name")
      offer("y@example.com", count: 90)
      expect(person.reload.default_alias.name).to eq("Real Name")
    end

    it "lets a user's person move off an address default too" do
      user = create(:user)
      address = create(:alias, user: user, person: user.person, name: "x@example.com")
      user.person.update!(default_alias: address)
      ingestor = described_class.new
      ingestor.send(:update_default_alias_for_person, create(:alias, person: user.person, name: "Real Name", sender_count: 50))
      expect(user.person.reload.default_alias).to eq(address)
      ingestor.send(:update_default_alias_for_person, create(:alias, person: user.person, name: "Real Name", email: address.email.upcase))
      expect(user.person.reload.default_alias).to have_attributes(name: "Real Name", email: address.email.upcase)
    end
  end

  describe "shown name with an untrusted author" do
    let(:list) { create(:mailing_list) }

    def ingest(from, id: "untrusted@example.com", to: nil, **)
      raw = raw_mail(id: id, from: from, date: Time.utc(1999, 1, 1), **)
      raw = raw.sub("To: list@example.com", "To: #{to}") if to
      described_class.new.ingest_raw(raw, mailing_list: list, trusted_author: false)
    end

    it "stays the same for a person with a default name" do
      known = create(:alias, :with_sent_messages, name: "x@example.com", email: "x@example.com")
      message = ingest("Better Name <x@example.com>")
      expect(message.sender).to have_attributes(name: "Better Name", person: known.person)
      expect(known.person.reload.display_name).to eq("x@example.com")
    end

    it "stays the same for a person without one, also with an old Date and for To" do
      person = create(:person)
      aliases = %w[x@example.com y@example.com].map { |email| create(:alias, person: person, name: "Real Name", email: email) }
      trusted_msg = create(:message, trusted_author: true)
      Mention.create!(message: trusted_msg, alias: aliases.first, person: person)
      person.update!(default_alias: nil)
      ingest("Other Name <x@example.com>", to: "Third Name <y@example.com>")
      expect(person.reload.default_alias).to be_nil
      expect(person.display_name).to eq("Real Name")
    end

    it "stays the same for a person who was only mentioned, on every page" do
      person = create(:person)
      create(:alias, :mention_only, person: person, name: "Real Name", email: "x@example.com")
      message = ingest("Other Name <x@example.com>")
      expect(message.sender.name).to eq("Other Name")
      expect(person.reload.display_alias.name).to eq("Real Name")
      api = Api::V1::PersonSerializer.new(person, Api::V1::Context.new(user: nil, token: nil, base_url: "https://hackorum.example"))
      expect(api.brief[:name]).to eq("Real Name")
    end

    it "is taken for a new person" do
      expect(ingest("New Name <new@example.com>").sender.person.default_alias.name).to eq("New Name")
    end
  end

  describe "#normalize_subject_for_threading" do
    it "strips prefixes, list tags, and (fwd)" do
      ingestor = described_class.new
      normalized = ingestor.send(:normalize_subject_for_threading, "Re: [HACKERS] Re: [PORTS] (fwd) Topic ABC")
      expect(normalized).to eq("topic abc")
    end
  end

  describe "#fallback_thread_lookup" do
    let!(:topic) { create(:topic) }
    let!(:root_msg) { create(:message, topic: topic, subject: "Anyone working on linux Alpha?", created_at: 2.days.ago) }
    let!(:root_aw) { create(:message, topic: topic, subject: "mmap and MAP_ANON", created_at: 2.days.ago) }
    let(:ingestor) { described_class.new }

    it "matches subjects with multiple prefixes and list tags" do
      subject = "Re: [HACKERS] Re: [PORTS] Anyone working on linux Alpha?"
      found = ingestor.send(:fallback_thread_lookup, subject, message_id: nil, references: [], sent_at: Time.current)
      expect(found).to eq(root_msg)
    end

    it "matches AW prefix with list tags to plain subject" do
      subject = "AW: [HACKERS] mmap and MAP_ANON"
      found = ingestor.send(:fallback_thread_lookup, subject, message_id: nil, references: [], sent_at: Time.current)
      expect(found).to eq(root_aw)
    end
  end

  describe "#ingest_raw with message activities" do
    let(:ingestor) { described_class.new }
    let(:mailing_list) { create(:mailing_list) }
    let(:user1) { create(:user, username: "user1") }
    let(:user2) { create(:user, username: "user2") }

    let(:raw_email) { raw_mail(id: "test123@example.com") }

    before do
      allow_any_instance_of(described_class).to receive(:create_users).and_return([])
      allow_any_instance_of(described_class).to receive(:add_mentions)
    end

    context "mention links" do
      it "links to topics referenced by archive urls" do
        sender_alias = create(:alias, email: "sender@example.com", user: user1)
        allow_any_instance_of(described_class).to receive(:build_from_aliases).and_return([ sender_alias ])
        other = create(:message, message_id: "other@example.com")
        ingestor.ingest_raw(raw_mail(id: "test123@example.com", body: "see https://postgr.es/m/other@example.com"),
                            mailing_list: mailing_list)

        mine = Message.find_by!(message_id: "test123@example.com").topic
        expect(TopicLink.where(kind: "mention").pluck(:topic_id, :other_topic_id, :direction))
          .to contain_exactly([ mine.id, other.topic_id, "out" ], [ other.topic_id, mine.id, "in" ])
      end
    end

    context "a merge between threading and insert" do
      it "puts the reply in the merged-into thread" do
        sender_alias = create(:alias, email: "sender@example.com", user: user1)
        allow_any_instance_of(described_class).to receive(:build_from_aliases).and_return([ sender_alias ])
        source = create(:topic)
        target = create(:topic)
        parent = create(:message, topic: source, message_id: "parent@example.com")
        stale_parent = Message.includes(:topic).find(parent.id)
        TopicMergeService.new(source_topic: source, target_topic: target, merged_by: nil, automatic: true).call
        allow_any_instance_of(described_class).to receive(:resolve_threading).and_return([ stale_parent, "" ])

        ingestor.ingest_raw(raw_email, mailing_list: mailing_list)

        expect(Message.find_by!(message_id: "test123@example.com").topic_id).to eq(target.id)
      end
    end

    context "activity creation" do
      it "creates activities for users who have starred the topic (excluding sender)" do
        sender_alias = create(:alias, email: "sender@example.com", user: user1)
        allow_any_instance_of(described_class).to receive(:build_from_aliases).and_return([ sender_alias ])

        first_message = ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
        topic = first_message.topic

        create(:topic_star, user: user2, topic: topic)

        reply_sender = create(:user, username: "replier")
        reply_sender_alias = create(:alias, email: "replier@example.com", user: reply_sender)
        reply_email = raw_mail(id: "reply123@example.com", subject: "Re: Test Subject", in_reply_to: "<test123@example.com>")
        allow_any_instance_of(described_class).to receive(:build_from_aliases).and_return([ reply_sender_alias ])

        reply_message = nil
        # Activities created for user1 and user2 (not reply_sender since they're the sender)
        expect {
          reply_message = ingestor.ingest_raw(reply_email, mailing_list: mailing_list)
        }.to change { Activity.where(activity_type: "topic_message_received").count }.by(2)

        activities = Activity.where(activity_type: "topic_message_received", subject: reply_message)
        expect(activities.pluck(:user_id)).to match_array([ user1.id, user2.id ])
      end
    end
  end

  describe "#ingest_raw mailing list association" do
    let(:ingestor) { described_class.new }
    let(:mailing_list) { create(:mailing_list, identifier: "pgsql-hackers", display_name: "hackers") }
    let(:other_list) { create(:mailing_list, identifier: "pgsql-bugs", display_name: "bugs") }

    let(:raw_email) { raw_mail(id: "list-test-123@example.com") }

    it "links the new message and its topic to the list" do
      msg = ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
      expect(msg.mailing_lists).to include(mailing_list)
      expect(msg.topic.mailing_lists).to include(mailing_list)
    end

    it "adds list association to existing message without updating it" do
      msg = ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
      original_body = msg.body

      msg2 = ingestor.ingest_raw(raw_email, mailing_list: other_list)
      expect(msg2.id).to eq(msg.id)
      expect(msg2.body).to eq(original_body)
      expect(msg2.mailing_lists).to include(mailing_list, other_list)
    end

    it "does not duplicate list association on re-import" do
      ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
      expect {
        ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
      }.not_to change { MessageMailingList.count }
    end
  end

  it "threads replies under the bare parent even when an old bracketed copy exists" do
    list = create(:mailing_list)
    create(:message, message_id: "<old@x>", state: "pending")
    parent = create(:message, message_id: "old@x")
    %i[in_reply_to references].each do |field|
      raw = raw_mail(id: "#{field}@x", field => "<old@x>")
      expect(described_class.new.ingest_raw(raw, mailing_list: list).reply_to).to eq(parent)
    end
  end

  describe "pending message echo" do
    let(:user)   { create(:user) }
    let(:sender) { create(:alias, user: user, email: "sender@example.com", name: "Sender") }
    let(:list)   { create(:mailing_list, post_address: "list@example.com") }
    let(:topic)  { create(:topic, creator: sender) }
    let!(:pending) {
      Message.create!(
        topic: topic, sender: sender, sender_person_id: sender.person_id,
        subject: "Re: hi", body: "sent body",
        message_id: "echo-test-1@hackorum.local",
        state: Message::STATE_PENDING,
        sent_at: 1.minute.ago,
        created_at: 1.minute.ago
      )
    }

    let(:raw_echo) { raw_mail(id: "echo-test-1@hackorum.local", from: "Sender <sender@example.com>", subject: "Re: hi", body: "sent body") }

    it "requires evidence even on the exact ID" do
      initial = topic.reload.message_count
      expect { described_class.new.ingest_raw(raw_echo, mailing_list: list) }.to raise_error(EmailIngestor::PendingConflict)
      expect(pending.reload).to be_pending
      expect(pending.message_mailing_lists.where(mailing_list: list)).not_to exist
      expect(topic.reload.message_count).to eq(initial)
    end
  end

  describe "pending echo with Gmail-rewritten Message-ID" do
    let(:user)   { create(:user) }
    let(:sender) { create(:alias, user: user, email: "sender@example.com", name: "Sender") }
    let(:list)   { create(:mailing_list, post_address: "list@example.com") }
    let(:parent_id) { "parent-thread@example.com" }
    let(:topic)  { create(:topic, creator: sender) }
    let!(:parent_msg) {
      Message.create!(
        topic: topic, sender: sender, sender_person_id: sender.person_id,
        subject: "Topic", body: "parent body",
        message_id: parent_id, state: Message::STATE_SENT,
        created_at: 1.hour.ago
      )
    }
    let(:pending_body) { "Hello, this is my reply body with enough length to match." }
    let!(:pending) {
      Message.create!(
        topic: topic, sender: sender, sender_person_id: sender.person_id,
        reply_to: parent_msg, reply_to_message_id: "<#{parent_id}>", sent_to_address: list.post_address,
        subject: "Re: Topic", body: pending_body,
        message_id: "<placeholder-uuid@hackorum.dev>",
        state: Message::STATE_PENDING,
        sent_at: 30.seconds.ago,
        created_at: 30.seconds.ago
      )
    }

    let(:gmail_echo_id) { "CABx_real_gmail_id@mail.gmail.com" }
    let(:echo_body) { pending_body }
    let(:echo_headers) { nil }
    let(:raw_echo) do
      raw_mail(id: gmail_echo_id, from: "Sender <sender@example.com>", subject: "Aw: Re: Topic",
               in_reply_to: "<#{parent_id}>", references: "<#{parent_id}>", headers: echo_headers, body: echo_body)
    end

    it "flips pending to sent, rewrites message_id and attaches the list, without a duplicate" do
      expect {
        described_class.new.ingest_raw(raw_echo, mailing_list: list, verified_list: list)
      }.not_to change { Message.count }
      pending.reload
      expect(pending.state).to eq(Message::STATE_SENT)
      expect(pending.message_id).to eq(gmail_echo_id)
      expect(pending.message_mailing_lists.where(mailing_list: list)).to exist
    end

    it "stars nothing when the address of an untrusted author gets an account later" do
      untrusted = described_class.new.ingest_raw(raw_echo.sub("sender@example.com", "later@example.com"), mailing_list: list, trusted_author: false)
      trusted = described_class.new.ingest_raw(raw_echo.sub("sender@example.com", "later@example.com").sub(gmail_echo_id, "b@example.com")
        .gsub(/^(In-Reply-To|References):.*\n/i, ""), mailing_list: list)
      user = create(:user)
      user.person.attach_alias!(untrusted.sender, user: user)
      expect(trusted.sender).to eq(untrusted.sender)
      expect(TopicStar.where(user: user).pluck(:topic_id)).to eq([ trusted.topic_id ])
    end

    it "rejects an untrusted author even by the exact Message-ID" do
      expect {
        described_class.new.ingest_raw(raw_echo, mailing_list: list, trusted_author: false)
      }.to change { Message.count }.by(1)
      expect(pending.reload.state).to eq(Message::STATE_PENDING)

      pending.update_columns(message_id: "exact@hackorum.dev")
      exact = raw_echo.sub(gmail_echo_id, "exact@hackorum.dev")
      expect {
        described_class.new.ingest_raw(exact, mailing_list: list, trusted_author: false)
      }.to raise_error(EmailIngestor::PendingConflict)
      expect(pending.reload).to be_pending
    end

    it "leaves pending intact when echo body does not contain pending body" do
      raw = raw_echo.sub(echo_body, "completely unrelated content here that is long enough")
      expect {
        described_class.new.ingest_raw(raw, mailing_list: list, verified_list: list)
      }.to change { Message.count }.by(1)
      expect(pending.reload.state).to eq(Message::STATE_PENDING)
    end

    it "skips confirmation when sender email differs" do
      raw = raw_echo.sub("sender@example.com", "someone-else@example.com")
      expect {
        described_class.new.ingest_raw(raw, mailing_list: list, verified_list: list)
      }.to change { Message.count }.by(1)
      expect(pending.reload.state).to eq(Message::STATE_PENDING)
    end

    it "skips confirmation outside the time window" do
      pending.update_columns(sent_at: 3.days.ago, created_at: 3.days.ago)
      expect {
        described_class.new.ingest_raw(raw_echo, mailing_list: list, verified_list: list)
      }.to change { Message.count }.by(1)
      expect(pending.reload.state).to eq(Message::STATE_PENDING)
    end

    it "skips confirmation when two pending rows match ambiguously" do
      Message.create!(
        topic: topic, sender: sender, sender_person_id: sender.person_id,
        reply_to: parent_msg, reply_to_message_id: "<#{parent_id}>", sent_to_address: list.post_address,
        subject: "Re: Topic", body: pending_body,
        message_id: "<another-placeholder@hackorum.dev>",
        state: Message::STATE_PENDING,
        sent_at: 20.seconds.ago,
        created_at: 20.seconds.ago
      )
      expect {
        described_class.new.ingest_raw(raw_echo, mailing_list: list, verified_list: list)
      }.to change { Message.count }.by(1)
      expect(pending.reload.state).to eq(Message::STATE_PENDING)
    end

    context "with a short body and attachments" do
      let(:pending_body) { "v3 attached." }
      let(:echo_file_name) { "v3-0001-fix.patch" }
      let(:echo_headers) { multipart }
      let(:echo_body) do
        <<~BODY
          --b
          Content-Type: text/plain; charset=UTF-8

          #{pending_body}

          --b
          Content-Type: text/x-patch; charset=US-ASCII
          Content-Disposition: attachment; filename="#{echo_file_name}"

          diff --git a/x b/x
          --b--
        BODY
      end

      before do
        create(:attachment, message: pending, file_name: "v3-0001-fix.patch",
               content_type: "text/x-patch", body: Base64.encode64("diff --git a/x b/x"))
      end

      it "checks file contents" do
        expect {
          described_class.new.ingest_raw(raw_echo, mailing_list: list, verified_list: list)
        }.not_to change { [ Message.count, Attachment.count ] }
        expect(pending.reload.message_id).to eq(gmail_echo_id)
      end

      context "when the pending body is empty" do
        let(:pending_body) { "" }

        it "checks file contents" do
          expect {
            described_class.new.ingest_raw(raw_echo, mailing_list: list, verified_list: list)
          }.not_to change { Message.count }
          expect(pending.reload.message_id).to eq(gmail_echo_id)
        end
      end

      context "when attachment names differ" do
        let(:echo_file_name) { "v4-0001-fix.patch" }

        it "does not match" do
          expect {
            described_class.new.ingest_raw(raw_echo, mailing_list: list, verified_list: list)
          }.to change { Message.count }.by(1)
          expect(pending.reload.state).to eq(Message::STATE_PENDING)
        end
      end
    end
  end

  describe "#fallback_thread_lookup scoped to list" do
    let(:ingestor) { described_class.new }
    let(:hackers_list) { create(:mailing_list, identifier: "pgsql-hackers", display_name: "hackers") }
    let(:bugs_list) { create(:mailing_list, identifier: "pgsql-bugs", display_name: "bugs") }

    let!(:hackers_topic) { create(:topic) }
    let!(:hackers_msg) do
      msg = create(:message, topic: hackers_topic, subject: "Parallel query plans", created_at: 2.days.ago)
      MessageMailingList.create!(message: msg, mailing_list: hackers_list)
      msg
    end

    let!(:bugs_topic) { create(:topic) }
    let!(:bugs_msg) do
      msg = create(:message, topic: bugs_topic, subject: "Parallel query plans", created_at: 2.days.ago)
      MessageMailingList.create!(message: msg, mailing_list: bugs_list)
      msg
    end

    it "only matches messages from the same list" do
      found = ingestor.send(:fallback_thread_lookup, "Re: Parallel query plans",
        message_id: nil, references: [], sent_at: Time.current, mailing_list: bugs_list)
      expect(found).to eq(bugs_msg)
    end
  end

  describe "#ingest_raw patch paths" do
    let(:ingestor) { described_class.new }
    let(:mailing_list) { create(:mailing_list) }

    def raw_email(body) = raw_mail(id: "inline-diff-1@example.com", subject: "Inline patch", body: body)

    it "populates patch_submission_files for inline-diff messages with no attachments" do
      body = "Here is a patch:\n\n--- a/src/inline.c\n+++ b/src/inline.c\n@@ -1 +1 @@\n-old\n+new\n"
      msg = ingestor.ingest_raw(raw_email(body), mailing_list: mailing_list)

      expect(msg.attachments).to be_empty
      expect(msg.patch_submission_files.pluck(:path)).to eq([ "src/inline.c" ])
    end

    it "recomputes patch paths when re-import updates the body" do
      msg = ingestor.ingest_raw(raw_email("plain text body"), mailing_list: mailing_list)
      expect(msg.patch_submission_files).to be_empty

      new_body = "--- a/src/two.c\n+++ b/src/two.c\n@@ -1 +1 @@\n"
      ingestor.ingest_raw(raw_email(new_body), mailing_list: mailing_list, update_existing: [ :body ])

      expect(msg.reload.patch_submission_files.pluck(:path)).to eq([ "src/two.c" ])
    end
  end

  describe "#ingest_raw date correction" do
    let(:ingestor) { described_class.new }
    let(:mailing_list) { create(:mailing_list) }

    def raw_email_at(sent_at, message_id:) = raw_mail(id: message_id, date: sent_at, body: "body text")

    it "resyncs the topic and participant timestamps when a corrected date moves it later" do
      original = Time.zone.parse("2026-01-10 12:00:00")
      msg = ingestor.ingest_raw(raw_email_at(original, message_id: "date-fix-1@example.com"),
                                mailing_list: mailing_list)
      topic = msg.topic
      expect(topic.reload.last_message_at).to be_within(1.second).of(original)

      corrected = Time.zone.parse("2026-02-20 08:30:00")
      ingestor.ingest_raw(raw_email_at(corrected, message_id: "date-fix-1@example.com"),
                          mailing_list: mailing_list, update_existing: [ :date ])

      expect(msg.reload.created_at).to be_within(1.second).of(corrected)
      expect(topic.reload.last_message_at).to be_within(1.second).of(corrected)
      expect(topic.last_message_id).to eq(msg.id)
      participant = TopicParticipant.find_by!(topic_id: msg.topic_id, person_id: msg.sender_person_id)
      expect(participant.last_message_at).to be_within(1.second).of(corrected)
      expect(participant.first_message_at).to be_within(1.second).of(corrected)
    end

    it "resyncs when the corrected date moves the message earlier" do
      original = Time.zone.parse("2026-03-15 09:00:00")
      msg = ingestor.ingest_raw(raw_email_at(original, message_id: "date-fix-2@example.com"),
                                mailing_list: mailing_list)
      topic = msg.topic

      corrected = Time.zone.parse("2026-01-05 07:15:00")
      ingestor.ingest_raw(raw_email_at(corrected, message_id: "date-fix-2@example.com"),
                          mailing_list: mailing_list, update_existing: [ :date ])

      expect(topic.reload.last_message_at).to be_within(1.second).of(corrected)
    end
  end

  describe "#ingest_raw header edge cases" do
    let(:list) { create(:mailing_list) }
    let(:ingestor) { described_class.new }

    def raw(id, **opts) = raw_mail(id: id, from: "Alice <alice@example.com>", subject: "Topic", date: nil, body: "hello", **opts)

    it "threads multi-id and prose In-Reply-To headers" do
      parent = ingestor.ingest_raw(raw("p1@x"), mailing_list: list)
      a = ingestor.ingest_raw(raw("c1@x", in_reply_to: "<zz@x> <p1@x>"), mailing_list: list)
      b = ingestor.ingest_raw(raw("c2@x", in_reply_to: "Your message of Mon <p1@x>"), mailing_list: list)

      expect(a.reply_to_message_id).to eq("p1@x")
      expect(b.reply_to).to eq(parent)
    end

    it "uses the nearest known reference" do
      root = ingestor.ingest_raw(raw("r@x"), mailing_list: list)
      mid = ingestor.ingest_raw(raw("m@x", in_reply_to: "<r@x>"), mailing_list: list)
      leaf = ingestor.ingest_raw(raw("l@x", references: "<r@x> <m@x>"), mailing_list: list)

      expect(leaf.reply_to).to eq(mid)
      expect(root).to be_present
    end

    it "mentions every To and Cc address once" do
      msg = ingestor.ingest_raw(raw("cc@x", headers: "Cc: bob@example.com, carol@example.com, Alice <alice2@example.com>"), mailing_list: list)

      expect(msg.mentions.map { |m| m.alias.email }).to contain_exactly("list@example.com", "bob@example.com", "carol@example.com", "alice2@example.com")
    end

    it "falls back to the html part when there is no text part" do
      html = "--b\nContent-Type: text/html; charset=UTF-8\n\n<p>Hello <b>world</b></p>\n--b--"
      msg = ingestor.ingest_raw(raw("html@x", headers: multipart("alternative"), body: html), mailing_list: list)

      expect(msg.body).to include("Hello world")
    end

    it "strips NUL from encoded subjects" do
      msg = ingestor.ingest_raw(raw("nul@x", subject: "=?UTF-8?Q?hi=00there?="), mailing_list: list)

      expect(msg.subject).to eq("hithere")
    end

    it "does not crash on an unparseable trusted Date" do
      msg = ingestor.ingest_raw(raw("date@x", date: "Mon, 32 Foo 2024 99:99:99"), mailing_list: list, trust_date: true)

      expect(msg).to be_persisted
    end
  end

  describe "#ingest_raw feed events" do
    let(:ingestor) { described_class.new }
    let(:mailing_list) { create(:mailing_list) }

    def raw_email(date: Time.current, id: "feed-1@example.com")
      raw_mail(id: id, from: "Sender <sender@example.com>", subject: "A patch", date: date, headers: multipart, body: <<~BODY)
        --b
        Content-Type: text/plain

        Patch attached.
        --b
        Content-Type: text/x-diff
        Content-Disposition: attachment; filename="0001-fix.patch"

        diff --git a/x b/x
        --- a/x
        +++ b/x
        @@ -1 +1 @@
        -a
        +b
        --b--
      BODY
    end

    def types_of(message)
      FeedEvent.where(message_id: message.id).order(:id).pluck(:event_type)
    end

    it "records the message, then the patchset, and nothing on re-ingestion" do
      msg = ingestor.ingest_raw(raw_email, mailing_list: mailing_list)

      expect(msg.is_patch_submission).to be(true)
      expect(types_of(msg)).to eq(%w[message.received patchset.posted])
      event = FeedEvent.find_by!(message_id: msg.id, event_type: "message.received")
      expect(event).to have_attributes(author_person_id: msg.sender_person_id)

      expect {
        ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
        ingestor.ingest_raw(raw_email, mailing_list: create(:mailing_list))
      }.not_to change(FeedEvent, :count)
    end

    it "gives late mail the highest id and its old date" do
      recent = ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
      old_date = Time.zone.parse("2011-05-06 07:08:09")

      late = ingestor.ingest_raw(raw_email(date: old_date, id: "feed-old@example.com"),
                                 mailing_list: mailing_list)

      late_event = FeedEvent.find_by!(message_id: late.id, event_type: "message.received")
      expect(late_event.id).to be > FeedEvent.where(message_id: recent.id).maximum(:id)
      expect(late_event.id).to eq(FeedEvent.where(event_type: "message.received").maximum(:id))
      expect(late_event.occurred_at).to eq(old_date)
      expect(late_event.created_at).to be_within(1.minute).of(Time.current)
    end

    it "follows a corrected date" do
      msg = ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
      fixed = Time.zone.parse("2012-01-02 03:04:05")

      ingestor.ingest_raw(raw_email(date: fixed), mailing_list: mailing_list, update_existing: [ :date ])

      expect(FeedEvent.where(message_id: msg.id).pluck(:occurred_at).uniq).to eq([ fixed ])
    end

    it "still ingests when the recorder fails, inside a caller's transaction too" do
      allow(FeedEvent).to receive(:insert_all).and_raise(ActiveRecord::StatementInvalid, "boom")
      allow(Rails.logger).to receive(:warn)

      msg = nil
      Message.transaction do
        msg = ingestor.ingest_raw(raw_email, mailing_list: mailing_list)
        expect(Message.where(id: msg.id).count).to eq(1)
      end

      expect(msg.reload.is_patch_submission).to be(true)
      expect(msg.attachments.count).to eq(1)
      expect(FeedEvent.count).to eq(0)
      expect(Rails.logger).to have_received(:warn).with(/message\.received/)
      expect(Rails.logger).to have_received(:warn).with(/patchset\.posted/)
    end

    it "does not record the echo of a pending message" do
      sender = create(:alias, email: "sender@example.com", name: "Sender")
      topic = create(:topic, creator: sender)
      pending = Message.create!(topic: topic, sender: sender, sender_person_id: sender.person_id,
                                subject: "A patch", body: "Patch attached.",
                                message_id: "feed-1@example.com", state: Message::STATE_PENDING,
                                sent_at: 1.minute.ago, created_at: 1.minute.ago)
      FeedEvents::Recorder.message_received(pending)

      expect {
        expect { ingestor.ingest_raw(raw_email, mailing_list: mailing_list) }.to raise_error(EmailIngestor::PendingConflict)
      }.not_to change(FeedEvent, :count)
      expect(pending.reload).to be_pending
    end
  end
end
