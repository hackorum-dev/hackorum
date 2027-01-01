require 'rails_helper'

RSpec.describe 'Refused notes', type: :request do
  let(:topic) { create(:topic) }

  before do
    create(:message, topic:)
    sign_in_as(create(:user))
  end

  it 'sends a refused note back, without the text if it is too long for the cookie', :aggregate_failures do
    post notes_path, params: { note: { body: '@nobodyhere short text', topic_id: topic.id } }
    follow_redirect!
    page = Nokogiri::HTML(response.body)
    expect(page.css('textarea').map(&:text).join).to include('@nobodyhere short text')
    expect(page.css('.note-error').map(&:text)).to include('Unknown mention: @nobodyhere')
    expect(page.css('.flash').size).to eq(1)

    [ "@nobodyhere #{'<' * 6000}", "@#{'x' * 6000}" ].each do |body|
      post notes_path, params: { note: { body:, topic_id: topic.id } }
      expect(response).to redirect_to(topic_path(topic))
      expect(flash[:alert]).to start_with('Unknown mention').and include('too long to keep')
    end
  end

  # a browser drops a cookie over 4096 bytes
  it 'fits into the cookie next to everything else in the session', :aggregate_failures do
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_call_original
    user = create(:user, password: 'secret', password_confirmation: 'secret')
    create(:alias, user:, person: user.person, email: 'me@example.com', verified_at: Time.current)
    post session_path, params: { email: 'me@example.com', password: 'secret' }
    _, raw = UserToken.issue!(purpose: 'add_alias', user:, email: 'other@example.com', ttl: 1.hour)
    get verification_path(token: raw)
    post settings_confirmation_path, params: { password: 'secret' }
    get settings_confirmation_path(page: 'account')
    note = NoteBuilder.new(author: user).create!(topic:, message: nil, body: 'ok')

    mention = "@#{'a' * 250} "
    [ 998, 999 ].each do |size|
      body = mention.ljust(size, 'x')
      patch note_path(note), params: { note: { body:, topic_id: '9' * 20, message_id: '9' * 20 } }
      expect(response).to have_http_status(:found)
      expect(flash[:note_error]['body'] || flash[:note_error][:body]).to eq(size == 998 ? body : nil)
      cookie = Array(response.headers['Set-Cookie']).flat_map(&:lines).grep(/\A_session_id=/).first
      expect(cookie.split(';').first.bytesize).to be_between(1000, 4096)
    end
  end
end
