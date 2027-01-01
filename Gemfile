source "https://rubygems.org"

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 8.1.4"
# The modern asset pipeline for Rails [https://github.com/rails/propshaft]
gem "propshaft"
gem "cssbundling-rails"
# Use postgresql as the database for Active Record
gem "pg", "~> 1.1"
# PostgreSQL-specific ActiveRecord extensions (UNION, CTE, etc.)
gem "active_record_extended"
# Use the Puma web server [https://github.com/puma/puma]
gem "puma", ">= 5.0"
# Use JavaScript with ESM import maps [https://github.com/rails/importmap-rails]
gem "importmap-rails"
# Hotwire's SPA-like page accelerator [https://turbo.hotwired.dev]
gem "turbo-rails"
# Hotwire's modest JavaScript framework [https://stimulus.hotwired.dev]
gem "stimulus-rails"
# Build JSON APIs with ease [https://github.com/rails/jbuilder]
gem "jbuilder"
gem "slim"
gem "kaminari"
gem "nokogiri"
gem "csv"
gem "redcarpet"
gem "parslet"

# Use Active Model has_secure_password [https://guides.rubyonrails.org/active_model_basics.html#securepassword]
gem "bcrypt", "~> 3.1"
gem "rack-attack"

# OmniAuth for Google OIDC
gem "omniauth"
gem "omniauth-rails_csrf_protection"
gem "omniauth-google-oauth2"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[ windows jruby ]

# Use the database-backed adapters for Rails.cache, Active Job, and Action Cable
gem "solid_cache"
gem "solid_queue"
gem "solid_cable"

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Deploy this application anywhere as a Docker container [https://kamal-deploy.org]
gem "kamal", require: false

# Add HTTP asset caching/compression and X-Sendfile acceleration to Puma [https://github.com/basecamp/thruster/]
gem "thruster", require: false

# Use Active Storage variants [https://guides.rubyonrails.org/active_storage_overview.html#transforming-images]
# gem "image_processing", "~> 1.2"

gem "faker"

gem "json_schemer"

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  gem "debug", platforms: %i[ mri windows ], require: "debug/prelude"

  # Static analysis for security vulnerabilities [https://brakemanscanner.org/]
  gem "brakeman", require: false

  # Dependency advisory scanner [https://github.com/rubysec/bundler-audit]
  gem "bundler-audit", require: false

  # Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
  gem "rubocop-rails-omakase", require: false

  gem "capybara"
  gem "selenium-webdriver"

  gem "rspec-rails"
  gem "factory_bot_rails"
  gem "shoulda-matchers"

  gem "webmock"
  gem "parallel_tests"
end

group :development do
  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"

  # Capture emails in-browser during development
  gem "letter_opener"
  gem "letter_opener_web"

  # Detect N+1 queries and unused eager loads
  gem "bullet"
end

# Per-request SQL timings and flamegraphs (enabled for dev + admin users in prod)
gem "rack-mini-profiler", "~> 5.0", ">= 5.0.2"

# Mountable Postgres insights (uses pg_stat_statements)
gem "pghero"

# Prometheus metrics, exported only when METRICS_ENABLED=1
gem "yabeda-rails", require: false
gem "yabeda-puma-plugin", require: false
gem "yabeda-prometheus", require: false
