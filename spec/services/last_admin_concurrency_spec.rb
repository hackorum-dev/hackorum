require "rails_helper"

RSpec.describe "Two admins that leave at the same time" do
  self.use_transactional_tests = false

  it "leave one behind" do
    admins = Array.new(2) { |i| User.create!(username: "leaving#{i}", admin: true, verified_at: Time.current) }
    allow_any_instance_of(AccountDeletionService).to receive(:delete_account_data).and_wrap_original do |original|
      sleep 0.3
      original.call
    end

    results = admins.map do |admin|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          AccountDeletionService.new(User.find(admin.id)).call
          :deleted
        rescue AccountDeletionService::LastSiteAdmin
          :refused
        end
      end
    end.map(&:value)

    expect(results).to contain_exactly(:deleted, :refused)
    expect(User.active.where(admin: true).count).to eq(1)
  ensure
    ids = admins.map(&:id)
    NameReservation.where(owner_type: "User", owner_id: ids).delete_all
    User.where(id: ids).delete_all
  end
end
