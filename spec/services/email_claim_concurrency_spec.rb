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
      aliases: Alias.maximum(:id) || 0,
      users: User.maximum(:id) || 0,
      people: Person.maximum(:id) || 0,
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
    PageLoadStat.where("id > ?", @max_ids[:page_load_stats]).delete_all
    UserToken.where("id > ?", @max_ids[:user_tokens]).delete_all
    Identity.where("id > ?", @max_ids[:identities]).delete_all
    NameReservation.where("id > ?", @max_ids[:name_reservations]).delete_all
    PersonMerge.where("id > ?", @max_ids[:person_merges]).delete_all
    Person.where("id > ?", @max_ids[:people]).update_all(default_alias_id: nil)
    Alias.where("id > ?", @max_ids[:aliases]).delete_all
    User.where("id > ?", @max_ids[:users]).delete_all
    Person.where("id > ?", @max_ids[:people]).delete_all
    expect(row_counts).to eq(@initial_counts)
  end

  def with_paused_first_lock(entered, release)
    original = EmailClaimLock.method(:with_lock)
    allow(EmailClaimLock).to receive(:with_lock) do |email, target_user: nil, &block|
      original.call(email, target_user: target_user) do |normalized|
        if Thread.current[:pause_on_claim_lock]
          entered << true
          release.pop
        end
        block.call(normalized)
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
    Alias.create!(person: archive_person, name: "Contrib", email: "work@example.com")
    Alias.create!(person: archive_person, name: "Contrib", email: "old@example.com")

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
    Alias.create!(person: source, name: "Contrib", email: "e@example.com")
    Alias.create!(person: target, name: "Contrib", email: "f@example.com")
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
end
