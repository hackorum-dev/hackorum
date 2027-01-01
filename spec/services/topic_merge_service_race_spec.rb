require "rails_helper"

RSpec.describe TopicMergeService, "racing other writers of the same topics" do
  self.use_transactional_tests = false

  let(:created) { {} }
  let(:threads) { [] }

  after do
    threads.each(&:kill).each { |thread| thread.join rescue nil }
    clean_up
  end

  def row_counts
    connection = ActiveRecord::Base.lease_connection
    connection.tables.to_h { |table| [ table, connection.select_value("SELECT count(*) FROM #{connection.quote_table_name(table)}") ] }
  end

  def setup_rows
    created[:counts] = row_counts
    created[:admin] = create(:user, admin: true)
    created[:source] = create(:topic, :with_messages)
    created[:target] = create(:topic, :with_messages)
  end

  def clean_up
    return unless created[:counts]

    topic_ids = [ created[:source].id, created[:target].id ]
    messages = Message.where(topic_id: topic_ids)
    aliases = Alias.where(id: messages.pluck(:sender_id) + Topic.where(id: topic_ids).pluck(:creator_id))
    people = Person.where(id: aliases.pluck(:person_id) + [ created[:admin].person_id ]).pluck(:id)
    aliases = Alias.where(person_id: people)
    WikiEdit.where(topic_id: topic_ids).delete_all
    BugState.where(topic_id: topic_ids).delete_all
    ClassificationState.where(topic_id: topic_ids).delete_all
    FeatureGroupTopic.where(topic_id: topic_ids).delete_all
    MessageMove.where(message_id: messages.select(:id)).delete_all
    TopicMerge.where(source_topic_id: topic_ids).delete_all
    TopicParticipant.where(topic_id: topic_ids).delete_all
    Topic.where(id: topic_ids).update_all(last_message_id: nil, merged_into_topic_id: nil)
    messages.delete_all
    Topic.where(id: topic_ids).delete_all
    Person.where(id: people).update_all(default_alias_id: nil)
    aliases.delete_all
    User.where(id: created[:admin].id).delete_all
    Person.where(id: people).delete_all
    expect(row_counts).to eq(created[:counts])
  end

  def merge_service
    source, target, admin = created.values_at(:source, :target, :admin)
    TopicMergeService.new(source_topic: Topic.find(source.id), target_topic: Topic.find(target.id), merged_by: admin)
  end

  # merge that stops right after its audit row until released
  def paused_merge(entered, release)
    merge_service.tap do |service|
      service.define_singleton_method(:record_message_moves!) do |merge|
        entered << true
        release.pop
        super(merge)
      end
    end
  end

  def in_thread(pid_queue, &block)
    thread = Thread.new do
      # or the example waits forever for a thread that is gone
      Thread.current.abort_on_exception = true
      ActiveRecord::Base.connection_pool.with_connection do |c|
        pid_queue << c.select_value("SELECT pg_backend_pid()")
        block.call
      end
    end
    thread.tap { threads << it }
  end

  def wait_until_blocked(pid)
    deadline = Time.current + 10
    until ActiveRecord::Base.lease_connection.select_value(<<~SQL)
      SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = #{Integer(pid)} AND wait_event_type = 'Lock')
    SQL
      raise "pid #{pid} never blocked" if Time.current > deadline

      sleep 0.05
    end
  end

  it "allows note and draft foreign keys to reference messages during confirmation and adoption" do
    setup_rows
    parent, child = created[:source].messages.order(:id).first(2)
    child.update_columns(reply_to_message_id: parent.message_id)
    pair = Message.where(id: [ parent.id, child.id ])
    Message.transaction do
      Outgoing::EchoMatch.lock_messages(Message.where(id: parent.id))
      expect(OrphanReplyLinker.link(child, parent)).to be(true)
      keys = Thread.new do
        Message.connection_pool.with_connection { pair.lock("FOR KEY SHARE NOWAIT").ids }
      end.value
      expect(keys).to contain_exactly(parent.id, child.id)
      raise ActiveRecord::Rollback
    end
  end

  it "lets a second merge of the source fail with a message instead of a unique violation" do
    setup_rows
    entered = Queue.new
    release = Queue.new
    pids = Queue.new

    first = in_thread(Queue.new) { paused_merge(entered, release).call }
    entered.pop
    second_service = merge_service
    second = in_thread(pids) { second_service.call }
    wait_until_blocked(pids.pop)
    release << true

    expect(first.value.success?).to be true
    result = second.value
    expect(result.success?).to be false
    expect(result.error).to include("already been merged")
    expect(TopicMerge.where(source_topic_id: created[:source].id).count).to eq(1)
  end

  it "makes a result writer that starts mid-merge wait and see the merged topic" do
    setup_rows
    entered = Queue.new
    release = Queue.new
    pids = Queue.new
    source_id = created[:source].id

    merge = in_thread(Queue.new) { paused_merge(entered, release).call }
    entered.pop
    writer = in_thread(pids) do
      Topic.transaction do
        Topic.hold_off_merge!(source_id)
        Topic.find(source_id).merged?
      end
    end
    wait_until_blocked(pids.pop)
    release << true

    expect(merge.value.success?).to be true
    expect(writer.value).to be true
  end

  it "makes a merge wait for a result writer that holds the topic" do
    setup_rows
    held = Queue.new
    release = Queue.new
    pids = Queue.new
    source_id = created[:source].id

    writer = in_thread(Queue.new) do
      Topic.transaction do
        Topic.hold_off_merge!(source_id)
        held << true
        release.pop
      end
    end
    held.pop
    service = merge_service
    merge = in_thread(pids) { service.call }
    wait_until_blocked(pids.pop)
    release << true

    writer.value
    expect(merge.value.success?).to be true
  end

  describe "with an edit of the bug" do
    let(:values) { { "verdict" => "confirmed_bug", "impact" => "high", "effect" => "error", "affected_versions" => %w[17] } }

    before do
      allow_any_instance_of(Classify::BotNote).to receive(:write_state!)
      setup_rows
      create(:bug_state, topic: created[:source])
      create(:bug_state, topic: created[:target])
      create(:classification_state, topic: created[:source], kind: "bug")
      create(:classification_state, topic: created[:target], kind: "bug")
    end

    def review(topic) = Bugs::Review.new(topic: Topic.find(topic.id), user: created[:admin])

    def edit_during_merge(topic)
      entered = Queue.new
      release = Queue.new
      pids = Queue.new
      merge = in_thread(Queue.new) { paused_merge(entered, release).call }
      entered.pop
      service = review(topic)
      edit = in_thread(pids) do
        yield service
      rescue Bugs::Review::Stale => e
        e
      end
      wait_until_blocked(pids.pop)
      release << true
      expect(merge.value.success?).to be true
      edit.value
    end

    it "refuses an edit of the thread that is merged away" do
      result = edit_during_merge(created[:source]) { |service| service.edit!(lock_version: nil, attrs: values) }
      expect(result).to be_a(Bugs::Review::Stale)
      expect(WikiEdit.count).to eq(0)
      expect(BugState.sole.impact).to eq("low")
    end

    it "lets an edit of the other thread wait for the merge" do
      result = edit_during_merge(created[:target]) { |service| service.edit!(lock_version: nil, attrs: values) }
      expect(result).to be_a(WikiEdit)
      expect(BugState.sole).to have_attributes(topic_id: created[:target].id, impact: "high")
    end

    it "makes a merge wait for an edit, then moves it" do
      held = Queue.new
      release = Queue.new
      pids = Queue.new
      service = review(created[:source])
      service.define_singleton_method(:known_values) do |state|
        held << true
        release.pop
        super(state)
      end
      edit = in_thread(Queue.new) { service.edit!(lock_version: nil, attrs: values) }
      held.pop
      merging = merge_service
      merge = in_thread(pids) { merging.call }
      wait_until_blocked(pids.pop)
      release << true

      edit.value
      expect(merge.value.success?).to be true
      expect(WikiEdit.pluck(:topic_id).uniq).to eq([ created[:target].id ])
      expect(BugState.sole).to have_attributes(topic_id: created[:target].id, impact: "high")
    end
  end
end
