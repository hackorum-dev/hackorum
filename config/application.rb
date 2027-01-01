require_relative "boot"

require "rails/all"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module Hackorum
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.0
    config.active_storage.variant_processor = :disabled

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])

    require_relative "../app/middleware/api_exceptions_app"
    config.exceptions_app = ApiExceptionsApp.new(ActionDispatch::PublicExceptions.new(Rails.public_path))

    require_relative "../app/middleware/discard_client_ip"
    config.middleware.insert_before ActionDispatch::RemoteIp, DiscardClientIp

    require_relative "../app/middleware/api_rate_limit_headers"
    config.middleware.insert_before ActionDispatch::ShowExceptions, ApiRateLimitHeaders

    require_relative "../app/middleware/verification_security_headers"
    config.middleware.insert_before ActionDispatch::ShowExceptions, VerificationSecurityHeaders

    require_relative "../app/middleware/csp_policy"
    require_relative "../app/middleware/csp_reports"

    initializer "csp.static_html" do |app|
      if app.config.public_file_server.enabled
        app.middleware.swap ActionDispatch::Static, CspPolicy::StaticHtml,
          app.paths["public"].first,
          index: app.config.public_file_server.index_name,
          headers: app.config.public_file_server.headers || {}
      end
    end

    require_relative "../app/middleware/site_method_override"
    config.middleware.swap Rack::MethodOverride, SiteMethodOverride

    require_relative "../app/middleware/bot_guard"
    config.middleware.insert_after ActionDispatch::Session::CookieStore, CspReports::SessionSkip
    config.middleware.insert_after CspReports::SessionSkip, BotGuard
    require_relative "../app/middleware/web_database_budget"
    config.middleware.insert_before BotGuard, WebDatabaseBudget

    # Rack::Attack is only in the stack once its railtie initializer ran
    initializer "bot_guard.check_endpoint", after: "rack-attack.middleware" do |app|
      require_relative "../app/middleware/bot_guard/check_endpoint"
      app.middleware.insert_after Rack::Attack, CspReports
      app.middleware.insert_after CspReports, BotGuard::CheckEndpoint
    end

    require_relative "../app/middleware/pending_migration_catcher"
    initializer "pending_migration_catcher.middleware", after: "active_record.migration_error" do |app|
      if app.config.active_record.migration_error
        app.middleware.insert_before ActiveRecord::Migration::CheckPending, PendingMigrationCatcher
        app.middleware.swap ActiveRecord::Migration::CheckPending, PendingMigrationCatcher::CheckPending,
          file_watcher: app.config.file_watcher
      end
    end
  end
end
