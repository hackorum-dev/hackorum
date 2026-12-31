require 'rails_helper'

RSpec.describe Identity, type: :model do
  describe '.send_authorized' do
    let(:user) { create(:user) }

    it 'includes identities with refresh_token and no revoked_at' do
      ok = create(:identity, user: user, refresh_token: 'r')
      create(:identity, user: user, refresh_token: nil)
      create(:identity, user: user, refresh_token: 'r', send_revoked_at: Time.current)

      expect(Identity.send_authorized).to contain_exactly(ok)
    end
  end

  describe 'encryption' do
    it 'stores refresh_token encrypted at rest' do
      id = create(:identity, refresh_token: 'plain-secret')
      raw = ActiveRecord::Base.connection.execute(
        "SELECT refresh_token FROM identities WHERE id=#{id.id}"
      ).first['refresh_token']
      expect(raw).not_to include('plain-secret')
      expect(id.reload.refresh_token).to eq('plain-secret')
    end

    it 'stores access_token encrypted at rest' do
      id = create(:identity, access_token: 'access-secret')
      raw = ActiveRecord::Base.connection.execute(
        "SELECT access_token FROM identities WHERE id=#{id.id}"
      ).first['access_token']
      expect(raw).not_to include('access-secret')
      expect(id.reload.access_token).to eq('access-secret')
    end
  end

  describe '#take_grant!' do
    let(:identity) {
      create(:identity, refresh_token: 'r', access_token: 'a', access_token_expires_at: 1.hour.from_now, scopes: 'x')
    }

    it 'deletes the tokens and returns the one to revoke' do
      expect(identity.take_grant!).to eq('r')
      expect(identity.reload).to have_attributes(refresh_token: nil, access_token: nil, access_token_expires_at: nil, scopes: nil)
      expect(identity.send_revoked_at).to be_present
    end

    it 'works with tokens that can not be decrypted' do
      break_tokens(identity)

      expect(Identity.find(identity.id).take_grant!).to be_nil
      expect(Identity.with_stored_tokens).to be_empty
    end
  end

  describe '#drop_unreadable_grant!' do
    it 'keeps tokens that were replaced meanwhile' do
      identity = create(:identity, refresh_token: 'r')
      break_tokens(identity)
      stale = Identity.find(identity.id)
      expect { stale.refresh_token }.to raise_error(ActiveRecord::Encryption::Errors::Decryption)
      identity.update!(refresh_token: 'new', access_token: 'new-a')

      expect(stale.drop_unreadable_grant!).to be(false)
      expect(identity.reload.refresh_token).to eq('new')
    end
  end

  def break_tokens(identity)
    Identity.connection.execute("UPDATE identities SET refresh_token = 'broken', access_token = 'broken' WHERE id = #{identity.id}")
  end
end
