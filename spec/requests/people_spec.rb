require 'rails_helper'

RSpec.describe 'People profile', type: :request do
  let!(:person_alias) { create(:alias, name: 'Profile Person', email: 'profile@example.com') }
  let(:person) { person_alias.person }

  describe 'window counter boxes' do
    let(:other_alias) { create(:alias, email: 'other@example.com') }

    before do
      own = create(:topic, creator_alias: person_alias, created_at: 3.days.ago)
      create(:message, topic: own, sender: person_alias, created_at: 3.days.ago, updated_at: 3.days.ago)
      create(:message, topic: own, sender: person_alias, created_at: 2.days.ago, updated_at: 2.days.ago)

      foreign = create(:topic, creator_alias: other_alias, created_at: 5.days.ago)
      create(:message, topic: foreign, sender: other_alias, created_at: 5.days.ago, updated_at: 5.days.ago)
      create(:message, topic: foreign, sender: person_alias, created_at: 1.day.ago, updated_at: 1.day.ago)
    end

    def summary_block(body)
      body[/<div class="activity-summary-groups">.*?<table/m]
    end

    def box_value(body, label)
      match = body.match(/<span class="summary-box-value">(\d+)<\/span><span class="summary-box-label">#{Regexp.escape(label)}<\/span>/)
      match && match[1].to_i
    end

    def box_classes(body, label)
      match = body.match(/<(?:div|a)[^>]*class="([^"]*)"[^>]*><span class="summary-box-value">\d+<\/span><span class="summary-box-label">#{Regexp.escape(label)}<\/span>/)
      match && match[1]
    end

    def threads_total(body)
      match = body.match(/<b>(\d+)<\/b> messages?<\/span>/)
      match && match[1].to_i
    end

    it 'reports identical numbers regardless of the active filters' do
      get person_path(person_alias.email)
      unfiltered = summary_block(response.body)
      expect(unfiltered).to be_present

      get person_path(person_alias.email), params: { filters: [ 'started_thread' ] }

      expect(summary_block(response.body)).to eq(unfiltered)
    end

    it 'still filters the message table' do
      get person_path(person_alias.email), params: { filters: [ 'started_thread' ] }

      # scope to the table body: the filter checkbox label also says
      # "Replied (other)", so scanning the whole page would always find one
      table = response.body[/<table class="activity-table">.*/m]
      expect(table.scan('Replied (other)').size).to eq(0)
    end

    it 'keeps the summary visible when the filters match nothing' do
      # none of the fixture messages carry a patch, so this filter empties the table
      get person_path(person_alias.email), params: { filters: [ 'sent_first_patch' ] }

      expect(response.body).to include('activity-summary-groups')
      expect(threads_total(response.body)).to eq(3)
      expect(response.body).to include('No recent activity.')
    end

    it 'renders the total consistent with the started/replied breakdown' do
      get person_path(person_alias.email)

      total = threads_total(response.body)
      started = box_value(response.body, 'Started')
      replied_own = box_value(response.body, 'Replied in own')
      replied_other = box_value(response.body, 'Replied to others')

      expect(total).to eq(3)
      expect(started + replied_own + replied_other).to eq(total)
    end

    it 'pluralizes the total for a single message' do
      solo_alias = create(:alias, name: 'Solo Person', email: 'solo@example.com')
      topic = create(:topic, creator_alias: solo_alias, created_at: 1.day.ago)
      create(:message, topic: topic, sender: solo_alias, created_at: 1.day.ago, updated_at: 1.day.ago)

      get person_path(solo_alias.email)

      # a hardcoded plural would render "<b>1</b> messages" - assert the real text
      expect(response.body).to include('<b>1</b> message<')
      expect(response.body).not_to include('<b>1</b> messages')
    end

    context 'with a first patch and a follow-up' do
      let!(:patch_alias) { create(:alias, name: 'Patch Person', email: 'patchy@example.com') }

      before do
        topic = create(:topic, creator_alias: patch_alias, created_at: 2.days.ago)
        create(:message, topic: topic, sender: patch_alias, created_at: 2.days.ago, updated_at: 2.days.ago, is_patch_submission: true)
        create(:message, topic: topic, sender: patch_alias, created_at: 1.day.ago, updated_at: 1.day.ago, is_patch_submission: true)
      end

      it 'splits the first patch and the follow-up and marks zero boxes', :aggregate_failures do
        get person_path(patch_alias.email)

        # a missing space here would render "of which2" - assert the real text
        expect(response.body).to include('of which <b>2</b> carried a patch')
        expect(box_value(response.body, 'New patch')).to eq(1)
        expect(box_value(response.body, 'Follow-up')).to eq(1)
        # no reply to a foreign thread happened, so that box is zero;
        # the started/patch boxes got a message each, so they are not
        expect(box_classes(response.body, 'Replied to others')).to include('zero')
        expect(box_classes(response.body, 'Started')).not_to include('zero')
      end
    end

    context 'replying twice in the same foreign thread' do
      let!(:topics_alias) { create(:alias, name: 'Topics Person', email: 'topics@example.com') }

      before do
        foreign = create(:topic, creator_alias: other_alias, created_at: 6.days.ago)
        create(:message, topic: foreign, sender: other_alias, created_at: 6.days.ago, updated_at: 6.days.ago)
        create(:message, topic: foreign, sender: topics_alias, created_at: 2.days.ago, updated_at: 2.days.ago)
        create(:message, topic: foreign, sender: topics_alias, created_at: 1.day.ago, updated_at: 1.day.ago)
      end

      it 'counts messages in the box but distinct topics in the sub-line' do
        get person_path(topics_alias.email)

        expect(box_value(response.body, 'Replied to others')).to eq(2)
        expect(response.body).to include('in 1 thread')
      end
    end

    context 'contribution calendar filtering' do
      let!(:cal_alias) { create(:alias, name: 'Calendar Person', email: 'calendar@example.com') }
      let(:cal_date) { Date.current - 10 }

      before do
        own = create(:topic, creator_alias: cal_alias, created_at: cal_date)
        create(:message, topic: own, sender: cal_alias, created_at: cal_date, updated_at: cal_date)

        foreign = create(:topic, creator_alias: other_alias, created_at: cal_date - 20)
        create(:message, topic: foreign, sender: other_alias, created_at: cal_date - 20, updated_at: cal_date - 20)
        create(:message, topic: foreign, sender: cal_alias, created_at: cal_date, updated_at: cal_date)
      end

      def day_tooltip(body, date)
        match = body.match(/title="#{Regexp.escape(date.iso8601)}: ([^"]+)"/)
        match && match[1]
      end

      it 'produces a different day count when filtered' do
        get person_path(cal_alias.email)
        unfiltered_tooltip = day_tooltip(response.body, cal_date)

        get person_path(cal_alias.email), params: { filters: [ 'started_thread' ] }
        filtered_tooltip = day_tooltip(response.body, cal_date)

        expect(unfiltered_tooltip).to eq('2 messages')
        expect(filtered_tooltip).to eq('1 message')
        expect(filtered_tooltip).not_to eq(unfiltered_tooltip)
      end
    end
  end

  describe 'stat strip' do
    def patch_thread(at, *authors)
      topic = create(:topic, creator_alias: person_alias, created_at: at)
      create(:message, topic: topic, sender: person_alias, is_patch_submission: true, created_at: at, updated_at: at)
      authors.each do |roles|
        commit = create(:commit, branches: [ 'master' ])
        create(:commit_topic, commit: commit, topic: topic)
        Array(roles).each { |role| CommitPerson.create!(commit: commit, role: role, person_id: person.id) }
      end
      topic
    end

    def credit_item(body, label)
      Nokogiri::HTML(body).css('.credit-item').find { |item| item.at_css('.credit-item-label')&.text == label }
    end

    it 'renders credits, hidden split, landed ratio and backports', :aggregate_failures do
      patch_thread(Date.new(2016, 6, 1), 'author')
      landed = patch_thread(Date.new(2018, 1, 1), %w[author committer])
      patch_thread(Date.new(2018, 2, 1))
      hidden = create(:topic, creator_alias: person_alias)
      MessageMailingList.create!(message: create(:message, topic: hidden, sender: person_alias),
                                 mailing_list: create(:mailing_list, hidden_by_default: true))

      CommitPerson.create!(commit: create(:commit, branches: [ 'master' ]), role: 'reviewer', person_id: person.id, source: 'committer')
      CommitPerson.create!(commit: create(:commit), role: 'author', person_id: person.id, source: 'llm', confidence: 0.9)
      master_sha = landed.commits.first.sha
      CommitPerson.create!(commit: create(:commit, branches: [ 'REL_17_STABLE' ], cherry_picked_from_sha: master_sha), role: 'author', person_id: person.id)
      CommitPerson.create!(commit: create(:commit, branches: [ 'REL_16_STABLE' ], cherry_picked_from_sha: master_sha), role: 'reviewer', person_id: person.id)

      get person_path(person_alias.email)

      # distinct commits: author+committer once, committer review and llm credit counted, backports not
      expect(response.body[/credits-hero-value">([^<]+)</, 1]).to eq('4')
      expect(credit_item(response.body, 'Reviewer').text).to include('1 as committer')
      expect(credit_item(response.body, 'Backports').at_css('.credit-item-value').text).to eq('1')
      expect(response.body).to include('3+1')
      expect(response.body).to include('1 more in hidden lists')
      # all-time patch tile, landed ratio only since 2017
      expect(response.body).to include('across 3 threads')
      expect(response.body).to include('1 / 2')
      expect(response.body).to include('50% of patch threads since 2017')
      expect(response.body).to include('style="width: 50%"')

      get person_contributions_path(person_alias.email, year: 2024)

      expect(response.body).not_to include('credits-hero-value')
      expect(response.body).to include('person-activity')
    end
  end

  describe 'notable thread links' do
    let!(:other_alias) { create(:alias, email: 'other-notable@example.com') }
    let!(:third_alias) { create(:alias, email: 'third-notable@example.com') }

    let!(:longest_topic) do
      t = create(:topic, creator_alias: person_alias, title: 'Longest Runner', created_at: Time.utc(2018, 1, 1))
      create(:message, topic: t, sender: person_alias, created_at: Time.utc(2018, 1, 1), updated_at: Time.utc(2018, 1, 1))
      create(:message, topic: t, sender: person_alias, created_at: Time.utc(2023, 1, 1), updated_at: Time.utc(2023, 1, 1))
      t
    end

    let!(:crowded_topic) do
      t = create(:topic, creator_alias: person_alias, title: 'Crowded Thread', created_at: Time.utc(2020, 1, 1))
      create(:message, topic: t, sender: person_alias, created_at: Time.utc(2020, 1, 1), updated_at: Time.utc(2020, 1, 1))
      create(:message, topic: t, sender: other_alias, sender_person_id: other_alias.person.id,
             created_at: Time.utc(2020, 1, 2), updated_at: Time.utc(2020, 1, 2))
      create(:message, topic: t, sender: third_alias, sender_person_id: third_alias.person.id,
             created_at: Time.utc(2020, 1, 3), updated_at: Time.utc(2020, 1, 3))
      t
    end

    let!(:chatty_topic) do
      t = create(:topic, creator_alias: person_alias, title: 'Chatty Thread', created_at: Time.utc(2021, 1, 1))
      5.times do |i|
        ts = Time.utc(2021, 1, 1) + i.days
        create(:message, topic: t, sender: person_alias, created_at: ts, updated_at: ts)
      end
      t
    end

    it 'renders and links three rows when three different threads win a slot each', :aggregate_failures do
      get person_path(person_alias.email)

      expect(response.body).to include(%(href="#{topic_path(longest_topic)}"))
      expect(response.body).to include(%(href="#{topic_path(crowded_topic)}"))
      expect(response.body).to include(%(href="#{topic_path(chatty_topic)}"))
      expect(response.body.scan('notable-row').size).to eq(4) # started + 3 distinct winners
      expect(response.body).to include('Longest running')
      expect(response.body).to include('Most participants')
      expect(response.body).to include('Most messages')
      expect(response.body.scan('Longest Runner').size).to eq(1)
      expect(response.body.scan('Crowded Thread').size).to eq(1)
      expect(response.body.scan('Chatty Thread').size).to eq(1)
    end
  end

  describe 'empty profile' do
    it 'renders the stat strip for a person with no activity at all' do
      ContributorMembership.create!(person: person, contributor_type: 'significant_contributor', email: person_alias.email)
      get person_path(person_alias.email)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('Messages sent')
      expect(response.body).to include('Commit credits')
    end
  end

  describe 'window box links' do
    it 'links the started box to a starter search over the period, upper bound exclusive' do
      person_alias.update_columns(sender_count: 1)
      start_date = WeekCalculation.week_start_date(2026, 3)
      get person_weekly_activity_path(person_alias.email, 2026, 3)

      expect(response.body).to include(CGI.escapeHTML(search_topics_path(
        q: "starter:\"profile@example.com\" first_after:#{start_date} first_before:#{start_date + 7}"
      )))
    end
  end

  describe 'patches tile link' do
    # is_patch_submission is only ever set via Message#recompute_patch_submission!,
    # which requires attachments.any?(&:patch_submission_candidate?) - so a patch
    # message always has a matching attachment. has:patch[from:] is therefore the
    # faithful link: it matches exactly what patches_sent counts.
    it 'renders the patches tile link as the bracket form, not two independently-ANDed selectors' do
      topic = create(:topic, creator_alias: person_alias, title: 'Attached Patch Thread')
      message = create(:message, topic: topic, sender: person_alias, is_patch_submission: true)
      create(:attachment, message: message)

      get person_path(person_alias.email)

      expect(response.body).to include(CGI.escapeHTML(search_topics_path(
        q: 'has:patch[from:"profile@example.com"]'
      )))
      expect(response.body).not_to include('from:"profile@example.com" has:patch')
    end

    it 'finds the patch through the linked search, with quoting still blocking a substring email' do
      collision_alias = create(:alias, email: 'xprofile@example.com')

      topic = create(:topic, creator_alias: person_alias, title: 'Attached Patch Thread')
      message = create(:message, topic: topic, sender: person_alias, is_patch_submission: true)
      create(:attachment, message: message)

      other_topic = create(:topic, creator_alias: collision_alias, title: 'Collision Patch Thread')
      other_message = create(:message, topic: other_topic, sender: collision_alias,
                              sender_person_id: collision_alias.person_id, is_patch_submission: true)
      create(:attachment, message: other_message)

      get search_topics_path, params: { q: 'has:patch[from:"profile@example.com"]' }

      expect(response.body).to include('Attached Patch Thread')
      expect(response.body).not_to include('Collision Patch Thread')
    end
  end

  describe 'email quoting on the profile tiles' do
    # deliberately a superstring containing profile@example.com, so unquoted
    # ILIKE '%profile@example.com%' would match this alias's email too
    let!(:collision_alias) { create(:alias, email: 'xprofile@example.com') }
    let(:collision_person) { collision_alias.person }

    it 'does not let the started-box search pull in an email that merely contains it' do
      own_topic = create(:topic, creator_alias: person_alias, title: 'Al Started This')
      create(:message, topic: own_topic, sender: person_alias, created_at: own_topic.created_at, updated_at: own_topic.created_at)

      other_topic = create(:topic, creator_alias: collision_alias, title: 'Cal Started This')
      create(:message, topic: other_topic, sender: collision_alias, sender_person_id: collision_person.id,
             created_at: other_topic.created_at, updated_at: other_topic.created_at)

      get person_path(person_alias.email)
      href_query = 'starter:"profile@example.com" first_after:' \
                   "#{30.days.ago.beginning_of_day.to_date} first_before:#{Date.current + 1}"
      expect(response.body).to include(CGI.escapeHTML(search_topics_path(q: href_query)))

      get search_topics_path, params: { q: href_query }

      expect(response.body).to include('Al Started This')
      expect(response.body).not_to include('Cal Started This')
    end

    it 'does not let the joined-box search pull in an email that merely contains it' do
      own_topic = create(:topic, creator_alias: collision_alias, title: 'Cal Owns This')
      create(:message, topic: own_topic, sender: person_alias, sender_person_id: person.id)

      get search_topics_path, params: { q: 'from:"profile@example.com"' }

      expect(response.body).to include('Cal Owns This')

      other_topic = create(:topic, creator_alias: collision_alias, title: 'Cal Alone Here')
      create(:message, topic: other_topic, sender: collision_alias, sender_person_id: collision_person.id)

      get search_topics_path, params: { q: 'from:"profile@example.com"' }

      expect(response.body).not_to include('Cal Alone Here')
    end
  end

  describe '30-day window consistency' do
    it 'keeps the started box and its search link on the same 30-day cutoff across a 31-day month' do
      travel_to Time.zone.local(2026, 7, 31, 12, 0, 0) do
        in_window = create(:topic, creator_alias: person_alias, title: 'Inside The Window',
                           created_at: Time.zone.local(2026, 7, 1, 0, 0, 1))
        create(:message, topic: in_window, sender: person_alias,
               created_at: in_window.created_at, updated_at: in_window.created_at)

        out_of_window = create(:topic, creator_alias: person_alias, title: 'Outside The Window',
                               created_at: Time.zone.local(2026, 6, 30, 23, 59, 59))
        create(:message, topic: out_of_window, sender: person_alias,
               created_at: out_of_window.created_at, updated_at: out_of_window.created_at)

        get person_path(person_alias.email)

        started = response.body.match(
          /<span class="summary-box-value">(\d+)<\/span><span class="summary-box-label">Started<\/span>/
        )[1].to_i
        expect(started).to eq(1) # only the in-window thread should land in the box

        range_start = 30.days.ago.beginning_of_day.to_date
        range_end = Date.current
        expected_query = "starter:\"#{person_alias.email}\" first_after:#{range_start} first_before:#{range_end + 1}"
        expect(response.body).to include(CGI.escapeHTML(search_topics_path(q: expected_query)))

        get search_topics_path, params: { q: expected_query }

        expect(response.body).to include('Inside The Window')
        expect(response.body).not_to include('Outside The Window')
      end
    end
  end

  describe 'activity tabs' do
    before { person_alias.update_columns(sender_count: 1) }

    it 'defers the commit frame until its panel becomes visible' do
      get person_path('profile@example.com')

      frame = Nokogiri::HTML(response.body).at_css('turbo-frame#person-commit-activity')
      expect(frame['loading']).to eq('lazy')
      expect(frame['src']).to eq(person_commits_path('profile@example.com'))
      # an empty body is what proves none of the commit queries ran
      expect(frame.children.reject { |node| node.text.strip.empty? }).to be_empty
      expect(response.body).not_to include('commit-activity-table')
    end

    it 'carries the week start into the commit frame so both calendars agree' do
      get person_path('profile@example.com', week_start: 'sun')

      frame = Nokogiri::HTML(response.body).at_css('turbo-frame#person-commit-activity')
      expect(frame['src']).to eq(person_commits_path('profile@example.com', week_start: 'sun'))
    end

    it 'activates the commit tab eagerly with ?tab=commits' do
      get person_path('profile@example.com', tab: 'commits')

      doc = Nokogiri::HTML(response.body)
      expect(doc.at_css('#profile-tab-commits')['aria-selected']).to eq('true')
      expect(doc.at_css('#profile-tab-messages')['aria-selected']).to eq('false')
      expect(doc.at_css('turbo-frame#person-commit-activity')['loading']).to be_nil
    end
  end
end
