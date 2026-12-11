# The test environment is used exclusively to run your application's
# test suite. You never need to work with it otherwise. Remember that
# your test database is "scratch space" for the test suite and is wiped
# and recreated between test runs. Don't rely on the data there!

# parallel_tests: one database per process, hackorum_test, hackorum_test2, ...
# the base url is kept for child processes, which inherit the suffixed one
if (n = ENV["TEST_ENV_NUMBER"].presence) && (url = ENV["PARALLEL_BASE_DATABASE_URL"] || ENV["DATABASE_URL"].presence)
  ENV["PARALLEL_BASE_DATABASE_URL"] = url
  ENV["DATABASE_URL"] = url.sub(%r{/([^/?]+)(\?|\z)}) { "/#{$1}#{n}#{$2}" }
end

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # While tests run files are not watched, reloading is not necessary.
  config.enable_reloading = false

  # Eager loading loads your entire application. When running a single test locally,
  # this is usually not necessary, and can slow down your test suite. However, it's
  # recommended that you enable it in continuous integration systems to ensure eager
  # loading is working properly before deploying your code.
  config.eager_load = ENV["CI"].present?

  # Configure public file server for tests with cache-control for performance.
  config.public_file_server.headers = { "cache-control" => "public, max-age=3600" }

  # Show full error reports.
  config.consider_all_requests_local = true
  config.cache_store = :null_store

  # Render exception templates for rescuable exceptions and raise for other exceptions.
  config.action_dispatch.show_exceptions = :rescuable

  # Disable request forgery protection in test environment.
  config.action_controller.allow_forgery_protection = false

  # Store uploaded files on the local file system in a temporary directory.
  config.active_storage.service = :test

  # Tell Action Mailer not to deliver emails to the real world.
  # The :test delivery method accumulates sent emails in the
  # ActionMailer::Base.deliveries array.
  config.action_mailer.delivery_method = :test

  # Set host to be used by links generated in mailer templates.
  config.action_mailer.default_url_options = { host: "hackorum.dev" }

  # Default from address for all mailers
  config.action_mailer.default_options = {
    from: "noreply@hackorum.dev"
  }

  # Print deprecation notices to the stderr.
  config.active_support.deprecation = :stderr

  # Raises error for missing translations.
  # config.i18n.raise_on_missing_translations = true

  # Annotate rendered view with file names.
  # config.action_view.annotate_rendered_view_with_filenames = true

  # Raise error when a before_action's only/except options reference missing actions.
  config.action_controller.raise_on_missing_callback_actions = true

  # Deterministic AR encryption keys for tests. Real values come from ENV in dev/prod.
  config.active_record.encryption.primary_key            = ENV.fetch("RAILS_AR_ENCRYPTION_PRIMARY_KEY", "test-primary-key-1234567890123456")
  config.active_record.encryption.deterministic_key      = ENV.fetch("RAILS_AR_ENCRYPTION_DETERMINISTIC_KEY", "test-deterministic-key-12345678901")
  config.active_record.encryption.key_derivation_salt    = ENV.fetch("RAILS_AR_ENCRYPTION_SALT", "test-salt-12345678901234567890123")
end
