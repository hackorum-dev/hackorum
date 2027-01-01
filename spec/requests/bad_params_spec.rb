require 'rails_helper'

RSpec.describe 'Malformed params', type: :request do
  let!(:topic) { create(:topic, last_message_at: 1.day.ago) }
  let!(:message) { create(:message, topic: topic, created_at: 1.day.ago) }

  it 'ignores an unparseable viewing_since' do
    get topics_path(viewing_since: 'abc')
    expect(response).to have_http_status(:ok)

    get topics_path(viewing_since: '2024-99-99')
    expect(response).to have_http_status(:ok)
  end

  it 'ignores an unparseable search cursor' do
    get search_topics_path(q: 'foo', cursor: 'x_1')
    expect(response).to have_http_status(:ok)

    get search_topics_path(q: 'foo', cursor: '2024-99-99_1')
    expect(response).to have_http_status(:ok)
  end

  it 'clamps longpage' do
    get search_topics_path(q: 'foo', longpage: -1)
    expect(response).to have_http_status(:ok)

    get search_topics_path(q: 'foo', longpage: 10**20)
    expect(response).to have_http_status(:ok)
  end

  it 'returns 404 for impossible report periods' do
    get monthly_report_path(year: 2024, month: 13)
    expect(response).to have_http_status(:not_found)

    get weekly_report_path(year: 2024, week: 60)
    expect(response).to have_http_status(:not_found)

    get weekly_report_path(year: 9999, week: 1)
    expect(response).to have_http_status(:not_found)
  end

  it 'returns 404 for impossible profile months' do
    al = create(:alias, email: 'someone@example.com')
    get person_monthly_activity_path(email: al.email, year: 2024, month: 13)
    expect(response).to have_http_status(:not_found)
  end

  it 'accepts a single string filter' do
    al = create(:alias, :with_sent_messages, email: 'someone@example.com')
    get person_path(email: al.email, filters: 'started_thread')
    expect(response).to have_http_status(:ok)
  end

  it 'does not resolve team templates against private teams' do
    user = create(:user)
    sign_in_as(user)
    team = create(:team, name: 'secret-team', visibility: :private)
    template = create(:saved_search, scope: 'team', team: nil, query: 'title:{{team_name}}')

    get search_topics_path(saved_search_id: template.id, team_id: team.id)
    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include('secret-team')
  end

  def expect_status(status, *paths)
    paths.each do |path|
      get path
      expect(response).to have_http_status(status), "#{path}: #{response.status}"
    end
  end

  it 'ignores lists and hashes where one value is expected', :aggregate_failures do
    expect_status(:ok,
                  '/topics?cursor[a]=b', '/topics/search?q=foo&cursor[a]=b', '/topics/search?q=foo&longpage[]=1',
                  "/topics/#{topic.id}?slug[]=x", "/topics/#{topic.id}/timeline?person[a]=1",
                  '/dashboard/bugs?page[]=1', '/dashboard/bugs/changes?page[]=1', '/dashboard/features?page[]=1',
                  '/dashboard/features?node[a]=b', '/dashboard/features/bubbles?node[a]=b',
                  '/reports/monthly/2024/2?filter[a]=b', '/reports/weekly/2024/2?filter[]=all')
    expect_status(:found, '/reports?year[]=1', '/reports?year=2024&week[a]=1&filter[a]=1')
  end

  it 'ignores times and ids that the database can not hold', :aggregate_failures do
    far = '%2B294277-01-01T00:00:00Z'
    expect_status(:ok,
                  "/topics?viewing_since=#{far}", "/topics/search?q=foo&viewing_since=#{far}",
                  "/topics/new_topics_count?q=foo&viewing_since=#{far}",
                  '/topics?cursor=294277-01-01_1', "/topics?cursor=2024-01-01_#{'9' * 25}",
                  "/dashboard/bugs?page=#{'9' * 20}", "/dashboard/bugs/changes?page=#{'9' * 20}")
  end

  it 'names a number in a query that the database can not take', :aggregate_failures do
    query = CGI.escape("messages:>#{'9' * 25}")
    get "/topics/search?q=#{query}"
    expect(response).to have_http_status(:ok)
    expect(response.body).to include('A value in the query is out of range')
    get "/topics/new_topics_count?q=#{query}"
    expect(response).to have_http_status(:unprocessable_content)
  end

  it 'answers 404 for activity periods far away', :aggregate_failures do
    al = create(:alias, :with_sent_messages, email: 'someone@example.com')
    [ 'activity', 'commits/activity' ].each do |kind|
      %w[month/999999999/1 month/-5000/1 week/99999999/1 9999999-01-01].each do |period|
        expect_status(:not_found, "/person/#{al.email}/#{kind}/#{period}")
      end
    end
    expect_status(:ok, "/person/#{al.email}?year[]=1")
  end

  it 'does not count report weeks and months from the end of the year' do
    expect_status(:not_found, '/reports/weekly/2024/-1', '/reports/monthly/2024/-1')
  end

  it 'answers 404 for periods with a huge number', :aggregate_failures do
    al = create(:alias, :with_sent_messages, email: 'someone@example.com')
    team = create(:team, visibility: :open)
    big = '9' * 20
    expect_status(:not_found, "/reports/weekly/2024/#{big}", "/reports/monthly/2024/#{big}", "/reports/weekly/#{big}/1")
    [ "/person/#{al.email}", "/team/#{team.name}" ].product(%w[activity commits/activity]).each do |base, kind|
      [ "month/2024/#{big}", 'month/2024/-1', "month/#{big}/1", "week/2024/#{big}", "week/#{big}/1" ].each do |period|
        expect_status(:not_found, "#{base}/#{kind}/#{period}")
      end
    end
  end

  it 'keeps the error of a view' do
    broken = Class.new { def method_missing(*) = raise(ArgumentError, 'boom') }.new
    allow(MailingList).to receive(:order).and_return([ broken ])
    expect { get '/topics' }.to raise_error(ActionView::Template::Error, 'boom')
  end

  it 'answers 400 for a null byte', :aggregate_failures do
    expect_status(:bad_request, '/topics/search?q=a%00b', '/topics/new_topics_count?q=a%00b', '/team/a%00b')
    post password_path, params: { email: "x\0@example.com" }
    expect(response).to have_http_status(:bad_request)
  end

  it 'answers 404 for a Message-ID that is no text' do
    expect_status(:not_found, '/messages/by-id/%25ff', '/messages/by-id/%2500', '/messages/by-id/%00')
  end

  it 'escapes the address in the old person links', :aggregate_failures do
    { 'a%20b' => 'a%20b', 'caf%C3%A9@x.y' => 'caf%C3%A9@x.y', 'a%3Fb' => 'a%3Fb' }.each do |given, target|
      get "/people/#{given}"
      expect(response).to redirect_to("/person/#{target}")
    end
  end

  it 'finds a topic by its id, whatever slug the query names' do
    other = create(:topic, slug: 'other-topic', title: 'Another thread')
    create(:message, topic: other)
    get "/topics/#{topic.id}?slug=other-topic"
    expect(response.body).not_to include('Another thread')
  end

  it 'keeps the query of a merged topic out of the address parts', :aggregate_failures do
    target = create(:topic)
    topic.update_columns(merged_into_topic_id: target.id)
    %w[host=evil.example port=99 protocol=ftp user=a&password=b script_name=/x host[]=1 tab=run].each do |query|
      get "/topics/#{topic.id}/timeline?#{query}"
      expect(response).to have_http_status(:moved_permanently)
      expect(response.location).to eq("http://www.example.com/topics/#{target.id}/timeline?#{query}")
    end
  end

  describe 'of a signed in user' do
    let(:user) { create(:user) }

    before { sign_in_as(user) }

    it 'stars a topic twice without an error' do
      2.times do
        post star_topic_path(topic)
        expect(response).to redirect_to(topic_path(topic))
      end
      expect(TopicStar.where(user:, topic:).count).to eq(1)
    end

    it 'accepts a star that another request saved in between' do
      saved = false
      other_request = lambda do |*args|
        next if saved || !args.last[:sql].start_with?('SELECT "topic_stars".*')
        saved = true
        TopicStar.create!(user:, topic:)
      end
      ActiveSupport::Notifications.subscribed(other_request, 'sql.active_record') { post star_topic_path(topic) }
      expect(saved).to be(true)
      expect(response).to redirect_to(topic_path(topic))
    end

    it 'takes odd parameters on admin pages', :aggregate_failures do
      user.update!(admin: true)
      expect_status(:ok,
                    '/admin/feature_groups?q[]=1', '/admin/imap_sync_states?page[]=1',
                    '/admin/imap_sync_states?pending_page[a]=1&candidate_page[]=1',
                    '/admin/triage_runs?waiting_page[]=1', "/admin/triage_runs?waiting_page=#{'9' * 20}",
                    '/admin/saved_searches?tab[a]=b',
                    '/admin/page_load_stats?from=9999999-01-01&to=9999999-01-02')
    end

    it 'marks a topic as seen up to its last message at most', :aggregate_failures do
      [ '9' * 25, '9223372036854775800' ].each do |id|
        post aware_topic_path(topic), params: { up_to_message_id: id }
        expect(response).to have_http_status(:ok)
      end
      post aware_topic_path(topic), params: { up_to_message_id: [ 1 ] }
      expect(response).to have_http_status(:ok)
      expect(ThreadAwareness.where(user:, topic:).pluck(:aware_until_message_id)).to eq([ message.id ])
    end

    it 'refuses an unknown mention setting' do
      patch settings_preferences_path, params: { user: { mention_restriction: 'x' } }
      expect(response).to redirect_to(settings_profile_path)
      expect(flash[:alert]).to include('Mention restriction')
      expect(user.reload.mention_restriction).to eq('anyone')
    end

    it 'refuses a name that the address has already' do
      al = create(:alias, user:, person: user.person, name: 'Me', email: 'me@example.com', verified_at: Time.current)
      expect { post settings_emails_path, params: { email: al.email, name: al.name } }.not_to change(Alias, :count)
      expect(response).to redirect_to(settings_account_path)
      expect(flash[:alert]).to be_present
    end

    it 'lets more than one user clear the username' do
      [ user, create(:user) ].each do |account|
        sign_in_as(account)
        patch settings_username_path, params: { user: { username: '' } }
        expect(response).to redirect_to(settings_profile_path)
        expect(account.reload.username).to be_nil
      end
    end
  end
end
