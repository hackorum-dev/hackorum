require 'rails_helper'

RSpec.describe UserToken, type: :model do
  it 'issues and consumes a token' do
    token, raw = UserToken.issue!(purpose: 'register', email: 'user@example.com', ttl: 5.minutes)
    expect(token).to be_persisted
    found = UserToken.consume!(raw, purpose: 'register')
    expect(found).to eq(token)
    expect(found).to be_consumed
    # Second consume fails
    expect(UserToken.consume!(raw, purpose: 'register')).to be_nil
  end

  it 'lets only one of two concurrent holders consume' do
    token, = UserToken.issue!(purpose: 'register', email: 'user@example.com', ttl: 5.minutes)
    other = UserToken.find(token.id)
    token.consume!
    expect { other.consume! }.to raise_error(UserToken::AlreadyConsumed)
  end

  it 'refuses to consume an expired token atomically' do
    token, = UserToken.issue!(purpose: 'register', email: 'expired@example.com', ttl: 5.minutes)
    travel 6.minutes do
      expect { token.consume! }.to raise_error(UserToken::AlreadyConsumed)
      expect(token.reload).not_to be_consumed
    end
  end

  it 'rolls consumption back with the surrounding transaction' do
    token, raw = UserToken.issue!(purpose: 'register', email: 'user@example.com', ttl: 5.minutes)
    ActiveRecord::Base.transaction do
      token.consume!
      raise ActiveRecord::Rollback
    end
    expect(UserToken.find_usable(raw)).to eq(token)
  end

  it 'consumes all unconsumed register and add_alias tokens for a normalized email' do
    user = create(:user)
    reg_a, = UserToken.issue!(purpose: 'register', email: 'Alice@Example.com', ttl: 1.hour)
    reg_b, = UserToken.issue!(purpose: 'register', email: ' alice@example.com ', ttl: 1.hour)
    add_tok, = UserToken.issue!(purpose: 'add_alias', user: user, email: 'ALICE@example.com', ttl: 1.hour)
    reset_tok, = UserToken.issue!(purpose: 'reset_password', user: user, email: 'alice@example.com', ttl: 30.minutes)
    other_tok, = UserToken.issue!(purpose: 'register', email: 'bob@example.com', ttl: 1.hour)

    UserToken.consume_for_email!('alice@example.com')

    expect(reg_a.reload).to be_consumed
    expect(reg_b.reload).to be_consumed
    expect(add_tok.reload).to be_consumed
    expect(reset_tok.reload).not_to be_consumed
    expect(other_tok.reload).not_to be_consumed
  end
end
