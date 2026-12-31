module AuthHelpers
  def sign_in_as(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:user_signed_in?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:session_current?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:recently_confirmed?).and_return(true)
  end
end

RSpec.configure do |config|
  config.include AuthHelpers, type: :request
end
