require "rails_helper"

RSpec.describe "Reset links at the same time" do
  self.use_transactional_tests = false

  it "stay within the limit" do
    user = create(:user)
    create(:alias, user: user, person: user.person, email: "race-reset@example.com", verified_at: Time.current)
    gate = Queue.new
    threads = Array.new(4) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          gate.pop
          Array.new(3) { UserToken.issue_password_reset!("race-reset@example.com") }
        end
      end
    end
    4.times { gate << true }

    expect(threads.flat_map(&:value).compact.size).to eq(5)
    expect(UserToken.where(user: user).count).to eq(5)
  ensure
    person = user.person
    UserToken.where(user: user).delete_all
    person.update_columns(default_alias_id: nil)
    Alias.where(person: person).delete_all
    user.delete
    person.delete
  end
end
