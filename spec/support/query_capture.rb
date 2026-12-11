module QueryCapture
  # cached: count query cache hits too, whose hit or miss can hang on the order rows come back in
  def captured_queries(cached: false)
    queries = []
    sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      next if payload[:name] == "SCHEMA"
      next if payload[:cached] && !cached
      next if payload[:sql] =~ /\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i

      queries << payload[:sql]
    end
    yield
    queries
  ensure
    ActiveSupport::Notifications.unsubscribe(sub)
  end
end

RSpec.configure do |config|
  config.include QueryCapture
end
