# triage refuses to run as root, which the specs do in the dev container
RSpec.configure do |config|
  config.before(:each, :triage_user) { allow(Process).to receive(:uid).and_return(1000) if Process.uid.zero? }
end
