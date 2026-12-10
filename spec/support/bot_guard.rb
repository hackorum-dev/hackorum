RSpec.configure do |config|
  config.after { BotGuard.reset! }
end
