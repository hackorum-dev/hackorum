require 'rails_helper'

RSpec.describe 'Account deletion', type: :request do
  let!(:user) { create(:user, password: 'secret', password_confirmation: 'secret') }
  let!(:team) { create(:team) }

  before do
    create(:alias, user: user, person: user.person, email: 'me@example.com', verified_at: Time.current)
    create(:team_member, team: team, user: user, role: 'admin')
    create(:identity, user: user, refresh_token: 'r-tok')
    post session_path, params: { email: 'me@example.com', password: 'secret' }
    expect(response).to redirect_to(root_path)
  end

  it 'drops team memberships, api tokens and the person, and revokes google grants', :aggregate_failures do
    create(:team_member, team: team, user: create(:user), role: 'admin')
    allow(OAuth::GoogleHttp).to receive(:post_form).and_return(double(code: '200', body: ''))
    ApiToken.issue!(user: user, name: 'x')
    person = user.person

    post settings_deletion_path, params: { confirmation: 'DELETE' }

    expect(response).to redirect_to(root_path)
    expect(TeamMember.where(user_id: user.id)).to be_empty
    expect(OAuth::GoogleHttp).to have_received(:post_form).with(Identity::REVOKE_URL, token: 'r-tok')
    expect(ApiToken.where(user_id: user.id)).to be_empty
    expect(user.reload.person_id).to be_nil
    expect(Person.exists?(person.id)).to be false
  end

  it 'refuses when the user is the only admin of a team' do
    create(:team_member, team: team, user: create(:user), role: 'member')

    post settings_deletion_path, params: { confirmation: 'DELETE' }

    expect(response).to redirect_to(settings_deletion_path)
    expect(flash[:alert]).to include(team.name)
    expect(user.reload.deleted_at).to be_nil
  end

  it 'deletes an account that sent mail through the site', :aggregate_failures do
    create(:team_member, team: team, user: create(:user), role: 'admin')
    allow(OAuth::GoogleHttp).to receive(:post_form).and_return(double(code: '200', body: ''))
    al = user.aliases.first
    identity = user.identities.first
    topic = create(:topic, creator_alias: al)
    msg = create(:message, topic: topic, sender: al, sender_person_id: user.person.id,
                 state: Message::STATE_SENT, sent_at: 1.hour.ago, sent_via_identity_id: identity.id)
    create(:outgoing_draft, user: user, topic: topic, reply_to_message: msg, sender_alias: al,
           identity: identity, status: OutgoingDraft::STATUS_SENT, sent_message: msg)

    post settings_deletion_path, params: { confirmation: 'DELETE' }

    expect(response).to redirect_to(root_path)
    expect(user.reload.deleted_at).to be_present
    expect(Identity.where(user_id: user.id)).to be_empty
    expect(OutgoingDraft.where(user_id: user.id)).to be_empty
    expect(msg.reload.sent_via_identity_id).to be_nil
  end
end
