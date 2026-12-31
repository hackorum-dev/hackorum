require "rails_helper"

RSpec.describe "Concurrent email and person claims", type: :request do
  self.use_transactional_tests = false

  before do
    @initial_counts = row_counts
    @max_ids = {
      user_tokens: UserToken.maximum(:id) || 0,
      identities: Identity.maximum(:id) || 0,
      name_reservations: NameReservation.maximum(:id) || 0,
      person_merges: PersonMerge.maximum(:id) || 0,
      topic_stars: TopicStar.maximum(:id) || 0,
      topic_participants: TopicParticipant.maximum(:id) || 0,
      messages: Message.maximum(:id) || 0,
      topics: Topic.maximum(:id) || 0,
      aliases: Alias.maximum(:id) || 0,
      users: User.maximum(:id) || 0,
      people: Person.maximum(:id) || 0,
      access_mails: AccessMail.maximum(:id) || 0,
      page_load_stats: PageLoadStat.maximum(:id) || 0
    }
  end

  after do
    clean_up
  end

  def row_counts
    conn = ActiveRecord::Base.lease_connection
    conn.tables.to_h { |t| [ t, conn.select_value("SELECT count(*) FROM #{conn.quote_table_name(t)}") ] }
  end

  def clean_up
    AccessMail.where("id > ?", @max_ids[:access_mails]).delete_all
    PageLoadStat.where("id > ?", @max_ids[:page_load_stats]).delete_all
    UserToken.where("id > ?", @max_ids[:user_tokens]).delete_all
    Identity.where("id > ?", @max_ids[:identities]).delete_all
    NameReservation.where("id > ?", @max_ids[:name_reservations]).delete_all
    PersonMerge.where("id > ?", @max_ids[:person_merges]).delete_all
    TopicStar.where("id > ?", @max_ids[:topic_stars]).delete_all
    TopicParticipant.where("id > ?", @max_ids[:topic_participants]).delete_all
    Topic.where("id > ?", @max_ids[:topics]).update_all(last_message_id: nil)
    Message.where("id > ?", @max_ids[:messages]).delete_all
    Topic.where("id > ?", @max_ids[:topics]).delete_all
    Person.where("id > ?", @max_ids[:people]).update_all(default_alias_id: nil)
    Alias.where("id > ?", @max_ids[:aliases]).delete_all
    User.where("id > ?", @max_ids[:users]).delete_all
    Person.where("id > ?", @max_ids[:people]).delete_all
    expect(row_counts).to eq(@initial_counts)
  end

  def add_established_message(topic, sender_alias, at: 10.months.ago)
    msg = Message.create!(
      topic: topic,
      sender: sender_alias,
      sender_person_id: sender_alias.person_id,
      subject: "Established mail",
      body: "body",
      state: Message::STATE_SENT,
      trusted_author: true,
      created_at: at,
      updated_at: at
    )
    msg.update_columns(created_at: at, updated_at: at)
    msg
  end

  def with_paused_first_lock(entered, release)
    original = EmailClaimLock.method(:with_lock)
    allow(EmailClaimLock).to receive(:with_lock) do |email, **users, &block|
      original.call(email, **users) do |normalized, authorized|
        if Thread.current[:pause_on_claim_lock]
          entered << true
          release.pop
        end
        block.call(normalized, authorized)
      end
    end
  end

  def in_thread(pid_queue, pause: false, &block)
    Thread.new do
      Thread.current[:pause_on_claim_lock] = pause
      ActiveRecord::Base.connection_pool.with_connection do |c|
        pid_queue << c.select_value("SELECT pg_backend_pid()")
        block.call
      end
    ensure
      Thread.current[:pause_on_claim_lock] = false
    end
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

  def new_session
    ActionDispatch::Integration::Session.new(Rails.application)
  end

  it "serializes Google signup competing with POST /verify registration for one normalized email" do
    token, raw = UserToken.issue!(purpose: "register", email: "race@example.com", ttl: 24.hours)
    mock_google_oauth(uid: "uid-race-concurrent", email: " RACE@Example.com ", name: "Google Racer")

    entered = Queue.new
    release = Queue.new
    pids = Queue.new
    with_paused_first_lock(entered, release)

    first = in_thread(Queue.new, pause: true) do
      sess = new_session
      sess.post "/auth/google_oauth2"
      sess.get sess.response.location
      sess.response.location
    end
    entered.pop

    second = in_thread(pids) do
      sess = new_session
      sess.post "/verify", params: {
        token: raw,
        username: "racer",
        name: "Form Racer",
        password: "secret123",
        password_confirmation: "secret123"
      }
      [ sess.response.location, sess.flash[:alert] ]
    end
    wait_until_blocked(pids.pop)
    release << true

    expect(first.value).to end_with("/")
    second_location, second_alert = second.value
    expect(second_location).to end_with("/session/new")
    expect(second_alert).to eq(VerificationsController::EMAIL_CLAIMED_REGISTER_ALERT)

    expect(User.where("id > ?", @max_ids[:users]).active.count).to eq(1)
    expect(Alias.by_email("race@example.com").pluck(:user_id).uniq.size).to eq(1)
    expect(token.reload).to be_consumed
  end

  it "serializes two unclaimed addresses of one archive Person on POST /verify so only one active User is created" do
    archive_person = Person.create!
    work_alias = Alias.create!(person: archive_person, name: "Contrib", email: "work@example.com")
    old_alias = Alias.create!(person: archive_person, name: "Contrib", email: "old@example.com")
    topic = Topic.create!(title: "Concurrency thread", creator: work_alias, creator_person: archive_person)
    add_established_message(topic, work_alias, at: 10.months.ago)
    add_established_message(topic, old_alias, at: 10.months.ago)

    token1, raw1 = UserToken.issue!(purpose: "register", email: "work@example.com", ttl: 24.hours)
    token2, raw2 = UserToken.issue!(purpose: "register", email: "old@example.com", ttl: 24.hours)

    entered = Queue.new
    release = Queue.new
    pids = Queue.new
    with_paused_first_lock(entered, release)

    first = in_thread(Queue.new, pause: true) do
      sess = new_session
      sess.post "/verify", params: {
        token: raw1,
        username: "first_claim",
        password: "secret123",
        password_confirmation: "secret123"
      }
      [ sess.response.location, sess.flash[:notice] ]
    end
    entered.pop

    second = in_thread(pids) do
      sess = new_session
      sess.post "/verify", params: {
        token: raw2,
        username: "second_claim",
        password: "secret123",
        password_confirmation: "secret123"
      }
      [ sess.response.location, sess.flash[:alert] ]
    end
    wait_until_blocked(pids.pop)
    release << true

    expect(first.value[1]).to eq("Registration complete. Please sign in.")
    expect(second.value[0]).to end_with("/session/new")
    expect(second.value[1]).to eq(VerificationsController::EMAIL_CLAIMED_REGISTER_ALERT)

    expect(User.active.where(person_id: archive_person.id).pluck(:username)).to eq([ "first_claim" ])
    expect(token1.reload).to be_consumed
    expect(token2.reload).not_to be_consumed
  end

  it "locks the target Person when an address is merged into it while waiting in a request" do
    source = Person.create!
    target = Person.create!
    e_alias = Alias.create!(person: source, name: "Contrib", email: "e@example.com")
    f_alias = Alias.create!(person: target, name: "Contrib", email: "f@example.com")
    topic = Topic.create!(title: "Merge race thread", creator: e_alias, creator_person: source)
    add_established_message(topic, e_alias, at: 10.months.ago)
    add_established_message(topic, f_alias, at: 10.months.ago)
    admin = User.create!(person: Person.create!, username: "merge_adm", admin: true, verified_at: Time.current)

    token_e, raw_e = UserToken.issue!(purpose: "register", email: "e@example.com", ttl: 24.hours)
    token_f, raw_f = UserToken.issue!(purpose: "register", email: "f@example.com", ttl: 24.hours)

    merged = Queue.new
    commit_merge = Queue.new
    f_checked = Queue.new
    finish_f = Queue.new
    allow(UserToken).to receive(:consume_for_email!).and_wrap_original do |m, email|
      if email == "f@example.com"
        f_checked << 1
        finish_f.pop
      end
      m.call(email)
    end

    merge_thread = in_thread(Queue.new) do
      ActiveRecord::Base.transaction do
        result = PersonMergeService.new(source_person: source, target_person: target, merged_by: admin).call
        merged << 1
        commit_merge.pop
        result.success?
      end
    end
    merged.pop

    e_pids = Queue.new
    e_thread = in_thread(e_pids) do
      sess = new_session
      sess.post "/verify", params: { token: raw_e, username: "user_e", password: "secret123", password_confirmation: "secret123" }
      [ sess.response.location, sess.flash[:notice] || sess.flash[:alert] ]
    end
    e_pid = e_pids.pop
    wait_until_blocked(e_pid)

    f_pids = Queue.new
    f_thread = in_thread(f_pids) do
      sess = new_session
      sess.post "/verify", params: { token: raw_f, username: "user_f", password: "secret123", password_confirmation: "secret123" }
      [ sess.response.location, sess.flash[:notice] || sess.flash[:alert] ]
    end

    wait_until_blocked(f_pids.pop)

    commit_merge << 1
    wait_until_blocked(e_pid) if f_checked.pop(timeout: 3)
    finish_f << 1

    expect(merge_thread.value).to be true
    results = [ e_thread.value, f_thread.value ]
    expect(results.map(&:last)).to contain_exactly(
      "Registration complete. Please sign in.",
      VerificationsController::EMAIL_CLAIMED_REGISTER_ALERT
    )
    expect(User.active.where(person_id: target.id).count).to eq(1)
    expect([ token_e.reload.consumed?, token_f.reload.consumed? ]).to contain_exactly(true, false)
  end

  it "restarts lock order without deadlock when a merge moves an alias to a lower-id Person during a claim" do
    low_target = Person.create!
    high_source = Person.create!
    expect(low_target.id).to be < high_source.id

    source_alias = Alias.create!(person: high_source, name: "High", email: "move-low@example.com")
    target_alias = Alias.create!(person: low_target, name: "Low", email: "low-main@example.com")
    topic = Topic.create!(title: "Low merge thread", creator: source_alias, creator_person: high_source)
    add_established_message(topic, source_alias, at: 10.months.ago)
    add_established_message(topic, target_alias, at: 10.months.ago)

    # Extra alias on high_source with a higher-id person to force multi-iteration discovery
    higher_person = Person.create!
    expect(higher_person.id).to be > high_source.id
    extra_alias = Alias.create!(person: higher_person, name: "Higher", email: "move-low@example.com")
    add_established_message(topic, extra_alias, at: 10.months.ago)

    admin = User.create!(person: Person.create!, username: "low_merge_adm", admin: true, verified_at: Time.current)
    token, raw = UserToken.issue!(purpose: "register", email: "move-low@example.com", ttl: 24.hours)

    merged = Queue.new
    commit_merge = Queue.new
    merge_thread = in_thread(Queue.new) do
      ActiveRecord::Base.transaction do
        res = PersonMergeService.new(source_person: high_source, target_person: low_target, merged_by: admin).call
        merged << 1
        commit_merge.pop
        res
      end
    end
    merged.pop

    claim_pids = Queue.new
    claim_thread = in_thread(claim_pids) do
      sess = new_session
      sess.post "/verify", params: {
        token: raw,
        username: "restarted_claimer",
        password: "secret123",
        password_confirmation: "secret123"
      }
      [ sess.response.location, sess.flash[:notice] || sess.flash[:alert] ]
    end
    wait_until_blocked(claim_pids.pop)

    commit_merge << 1

    expect(merge_thread.value.success?).to be(true)
    expect(claim_thread.value[1]).to eq("Registration complete. Please sign in.")
    expect(token.reload).to be_consumed
    user = User.find_by!(username: "restarted_claimer")
    expect(user.person_id).to eq(low_target.id)
    expect(Person.find_by(id: higher_person.id)).to be_nil
  end

  it "fails PersonMergeService cleanly without an audit row when a concurrent claim adopts the source first" do
    source = Person.create!
    target = Person.create!
    Alias.create!(person: source, name: "Race Source", email: "adopt-race@example.com")
    Alias.create!(person: target, name: "Race Target", email: "target-race@example.com")
    admin = User.create!(person: Person.create!, username: "race_adm", admin: true, verified_at: Time.current)
    token, raw = UserToken.issue!(purpose: "register", email: "adopt-race@example.com", ttl: 24.hours)

    entered = Queue.new
    release = Queue.new
    with_paused_first_lock(entered, release)

    claim_thread = in_thread(Queue.new, pause: true) do
      sess = new_session
      sess.post "/verify", params: {
        token: raw,
        username: "adopter",
        password: "secret123",
        password_confirmation: "secret123"
      }
      sess.flash[:notice]
    end
    entered.pop

    merge_pids = Queue.new
    merge_thread = in_thread(merge_pids) do
      PersonMergeService.new(source_person: source, target_person: target, merged_by: admin).call
    end
    wait_until_blocked(merge_pids.pop)

    release << true

    expect(claim_thread.value).to eq("Registration complete. Please sign in.")
    merge_result = merge_thread.value
    expect(merge_result.success?).to be(false)
    expect(merge_result.error).to match(/user account/i)
    expect(PersonMerge.where("id > ?", @max_ids[:person_merges])).to be_empty
    expect(token.reload).to be_consumed
  end

  it "fails PersonMergeService cleanly without an audit row when the source is concurrently deleted by another merge" do
    source = Person.create!
    target1 = Person.create!
    target2 = Person.create!
    Alias.create!(person: source, name: "Double Merge Source", email: "dbl-src@example.com")
    Alias.create!(person: target1, name: "Double Merge T1", email: "dbl-t1@example.com")
    Alias.create!(person: target2, name: "Double Merge T2", email: "dbl-t2@example.com")
    admin = User.create!(person: Person.create!, username: "dbl_adm", admin: true, verified_at: Time.current)

    locked = Queue.new
    commit_first = Queue.new
    first_thread = in_thread(Queue.new) do
      ActiveRecord::Base.transaction do
        res = PersonMergeService.new(source_person: source, target_person: target1, merged_by: admin).call
        locked << 1
        commit_first.pop
        res
      end
    end
    locked.pop

    second_pids = Queue.new
    second_thread = in_thread(second_pids) do
      PersonMergeService.new(source_person: source, target_person: target2, merged_by: admin).call
    end
    wait_until_blocked(second_pids.pop)

    commit_first << 1

    expect(first_thread.value.success?).to be(true)
    second_result = second_thread.value
    expect(second_result.success?).to be(false)
    expect(second_result.error).to match(/not found/i)
    expect(PersonMerge.where("id > ?", @max_ids[:person_merges]).count).to eq(1)
  end

  it "serializes AccountDeletionService and add_alias POST /verify without deadlock" do
    person = Person.create!
    user = User.create!(
      person: person,
      username: "del_race_usr",
      password: "secret123",
      password_confirmation: "secret123",
      verified_at: Time.current
    )
    own_alias = Alias.create!(person: person, user: user, name: "Del User", email: "del-race@example.com", verified_at: Time.current)
    person.update!(default_alias_id: own_alias.id)
    topic = Topic.create!(title: "Del race thread", creator: own_alias, creator_person: person)
    add_established_message(topic, own_alias, at: 10.months.ago)

    extra_person = Person.create!
    extra_alias = Alias.create!(person: extra_person, name: "Extra", email: "del-race-extra@example.com")
    _token, raw = UserToken.issue!(purpose: "add_alias", user: user, email: "del-race-extra@example.com", ttl: 1.hour)

    sess = new_session
    sess.post "/session", params: { email: "del-race@example.com", password: "secret123" }
    expect(sess.response.location).to end_with("/")

    del_locked = Queue.new
    release_del = Queue.new
    allow_any_instance_of(AccountDeletionService).to receive(:delete_account_data).and_wrap_original do |orig, *args|
      res = orig.call(*args)
      del_locked << true
      release_del.pop
      res
    end

    del_thread = in_thread(Queue.new) do
      AccountDeletionService.new(user).call
      :deleted
    end
    del_locked.pop

    verify_pids = Queue.new
    verify_thread = in_thread(verify_pids) do
      sess.post "/verify", params: { token: raw }
      [ sess.response.status, sess.response.location, sess.flash[:alert] ]
    end
    wait_until_blocked(verify_pids.pop)

    release_del << true

    expect(del_thread.value).to eq(:deleted)
    status, location, alert = verify_thread.value
    expect(status).to eq(302)
    expect(location).to end_with("/session/new")
    expect(alert).to eq(AccountAccess::SESSION_ENDED)

    expect(user.reload.deleted_at).to be_present
    expect(user.person_id).to be_nil
    expect(extra_alias.reload.user_id).to be_nil
    expect(extra_alias.person_id).to eq(extra_person.id)
  end

  it "lets two imports change the default name of the same person" do
    person = create(:person)
    plain = create(:alias, person: person, name: "import0@example.net", email: "import0@example.net")
    named = Array.new(2) { |i| create(:alias, person: person, name: "Real Name", email: "import#{i}@example.net") }
    person.update_columns(default_alias_id: plain.id)
    topics = create_list(:topic, 2, creator_alias: plain)
    barrier = Concurrent::CyclicBarrier.new(2)

    results = named.zip(topics).map do |sender, topic|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Message.transaction do
            add_established_message(topic, Alias.find(sender.id))
            barrier.wait(5)
            EmailIngestor.new.send(:update_default_alias_for_person, Alias.find(sender.id))
          end
          :ok
        rescue ActiveRecord::Deadlocked
          :deadlock
        end
      end
    end.map(&:value)

    expect(results).to eq(%i[ok ok])
    expect(person.reload.default_alias.name).to eq("Real Name")
  end
end
