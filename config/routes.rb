Rails.application.routes.draw do
  scope path: "dashboard" do
    get "features", to: "feature_dashboard#index", as: :feature_dashboard
    get "features/bubbles", to: "feature_dashboard#bubbles", as: :feature_dashboard_bubbles
    resources :bugs, only: :index do
      get :changes, on: :collection
      get :random, on: :collection
      get :threads, on: :collection, defaults: { format: :json }
      get :groups, on: :collection, defaults: { format: :json }
    end
  end
  [ "", "/changes", "/random" ].each do |suffix|
    get "/bugs#{suffix}", to: redirect { |_params, req|
      "/dashboard/bugs#{suffix}#{"?#{req.query_string}" if req.query_string.present?}"
    }, status: 301
  end
  get "features/new", to: "feature_group_reviews#new", as: :new_feature_group
  post "features", to: "feature_group_reviews#create"
  get "features", to: redirect("/dashboard/features"), as: :feature_groups
  resources :feature_groups, path: "features", param: :slug, only: :show do
    resource :review, only: [ :edit, :update ], controller: "feature_group_reviews" do
      post :agree
      post :revert
    end
  end
  namespace :admin do
    root "dashboard#show"
    resources :patchset_runs, only: [ :index, :show ] do
      post :requeue, on: :member
    end
    resources :classification_runs, only: [ :index, :show ] do
      post :requeue, on: :member
    end
    resources :triage_runs, only: [ :index, :show ] do
      post :requeue, on: :member
      post :queue_topic, on: :collection
    end
    resources :triage_holds, only: :index, param: :topic_id do
      post :release, on: :member
      post :clear, on: :member
    end
    resources :triage_dismissals, only: [] do
      post :link, on: :collection, action: :dismiss_link
      post :commit, on: :collection, action: :remove_commit_link
    end
    resources :users, only: [ :index ] do
      member do
        post :toggle_admin
        get :new_email
        post :confirm_email
        post :add_email
      end
      resources :features, only: [ :index, :create, :destroy ],
        controller: "user_features", param: :name
    end
    resources :people, only: [ :index ] do
      resource :merge, controller: "person_merges", only: [ :new, :create ] do
        post :preview
      end
    end
    resources :person_merges, only: [ :index ]
    resources :email_changes, only: [ :index ]
    resources :imap_sync_states, only: [ :index ] do
      post :acknowledge, on: :collection
    end
    resources :topic_merges, only: [ :index ]
    resources :topics, only: [] do
      resource :merge, controller: "topic_merges", only: [ :new, :create ] do
        post :preview
      end
    end
    resources :page_load_stats, only: [ :index ]
    resources :outgoing_messages, only: [ :index ]
    resources :mailing_lists, only: [ :index, :new, :create, :edit, :update ]
    resources :mailboxes, only: [ :index, :new, :create, :edit, :update, :destroy ] do
      member do
        post :disable
        post :enable
        get :confirm_destroy
      end
      resources :addresses, only: [ :create, :destroy ], controller: "mailbox_addresses"
    end
    resources :global_tags, only: [ :index, :new, :create, :edit, :update, :destroy ] do
      member do
        post :retire
        post :unretire
      end
    end
    resources :feature_groups, only: [ :index, :show, :edit, :update, :destroy ] do
      collection do
        get :duplicates
        post :dismiss_pair
      end
      member do
        post :merge
        post :override_version
        delete :clear_version
        post :recompute_versions
        post :dissolve
      end
    end
    resources :feature_group_memberships, only: [ :create, :update, :destroy ], param: :topic_id do
      delete :release, on: :member
    end
    resources :saved_searches
    resources :features, only: [ :index, :show ], param: :name do
      resources :enrollments, only: [ :create, :destroy ], param: :user_id, controller: "feature_enrollments"
      resources :team_enrollments, only: [ :create, :destroy ], param: :team_id, controller: "feature_team_enrollments"
    end
    if defined?(PgHero)
      constraints AdminConstraint.new do
        mount PgHero::Engine, at: "/pghero"
      end
    end
  end

  scope path: "api/lineage", module: "lineage_api", as: "api_lineage", defaults: { format: :json } do
    resources :claims, only: [ :create, :destroy ] do
      member do
        get :bundle
        post :result
      end
    end
    get "queue", to: "queue#show"
  end

  scope path: "api/classify", module: "classify_api", as: "api_classify", defaults: { format: :json } do
    resources :claims, only: [ :create, :destroy ] do
      member do
        get :bundle
        post :result
      end
    end
    get "queue", to: "queue#show"
  end

  scope path: "api/triage", module: "triage_api", as: "api_triage", defaults: { format: :json } do
    resources :claims, only: [ :create, :destroy ] do
      member do
        get :bundle
        post :result
        post :heartbeat
      end
    end
    get "queue", to: "queue#show"
    get "topics/:id/bundle", to: "topics#bundle", as: :topic_bundle
  end

  namespace :api, defaults: { format: :json } do
    namespace :v1, format: false do
      get "me", to: "me#show"
      get "me/saved_searches", to: "me/saved_searches#index"
      get "me/activities", to: "me/activities#index"
      get "openapi.json", to: "openapi#show"
      get "openapi.yaml", to: "openapi#show", defaults: { format: :yaml }
      get "guide.md", to: "openapi#guide"
      get "mailing_lists", to: "mailing_lists#index"
      get "people/:email", to: "people#show", constraints: { email: %r{[^/]+} }
      get "people/:email/topics", to: "people#topics", constraints: { email: %r{[^/]+} }
      get "people/:email/patchsets", to: "people#patchsets", constraints: { email: %r{[^/]+} }
      get "topics", to: "topics#index"
      get "topics/:id", to: "topics#show", constraints: { id: /[A-Za-z0-9._-]+/ }
      get "topics/:id/messages", to: "messages#index", constraints: { id: /[A-Za-z0-9._-]+/ }
      get "topics/:id/patchsets", to: "patchsets#index", constraints: { id: /[A-Za-z0-9._-]+/ }
      get "topics/:id/commits", to: "commits#index", constraints: { id: /[A-Za-z0-9._-]+/ }
      get "topics/:id/notes", to: "notes#index", constraints: { id: /[A-Za-z0-9._-]+/ }
      get "topics/:id/lineage", to: "lineage#show", constraints: { id: /[A-Za-z0-9._-]+/ }
      get "messages/lookup", to: "messages#lookup"
      get "messages/:id", to: "messages#show", constraints: { id: /\d+/ }
      get "attachments/:id", to: "attachments#show", constraints: { id: /\d+/ }
      get "attachments/:id/content", to: "attachments#content", constraints: { id: /\d+/ }
      get "branches", to: "branches#index"
      get "branches/:id", to: "branches#show", constraints: { id: /\d+/ }
      get "branches/:id/ci_runs", to: "ci_runs#index", constraints: { id: /\d+/ }
      get "events", to: "events#index"
      get "drafts", to: "drafts#index"
      post "drafts", to: "drafts#create"
      get "drafts/:id", to: "drafts#show", constraints: { id: /\d+/ }
      patch "drafts/:id", to: "drafts#update", constraints: { id: /\d+/ }
      delete "drafts/:id", to: "drafts#destroy", constraints: { id: /\d+/ }
      post "drafts/:id/attachments", to: "draft_attachments#create", constraints: { id: /\d+/ }
      delete "drafts/:id/attachments/:attachment_id", to: "draft_attachments#destroy", constraints: { id: /\d+/, attachment_id: /\d+/ }
      get "agentic_reviews", to: "agentic_reviews#show"
      put "agentic_reviews", to: "agentic_reviews#update"
      delete "agentic_reviews", to: "agentic_reviews#destroy"

      # keep last
      match "(*unmatched)(.:format)", to: "errors#not_found", via: :all
    end
  end
  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  get "up" => "rails/health#show", as: :rails_health_check

  if Hackorum::Metrics.enabled?
    require "yabeda/prometheus/exporter"
    mount Yabeda::Prometheus::Exporter => "/metrics"
  end

  if Rails.env.development?
    get "preview/maintenance" => ->(env) {
      PendingMigrationCatcher.new(nil).send(:render_maintenance_page)
    }
  end
  get "messages/by-id/*message_id", to: "messages#by_message_id", as: :message_by_id,
      constraints: { format: /html|json/ }, defaults: { format: "html" }

  # Render dynamic PWA files from app/views/pwa/* (remember to link manifest in application.html.erb)
  # get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  # get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  root "topics#index"

  # Settings namespace
  namespace :settings do
    root "accounts#show"
    resource :account, only: [ :show ]
    delete "sessions", to: "sessions#destroy", as: :sessions
    resource :confirmation, only: [ :show, :create ]
    resource :profile, only: [ :show ]
    resource :password, only: [ :show ]
    resource :import, only: [ :show, :create ]
    resource :deletion, only: [ :show, :create ]
    resources :saved_searches
    resource :mailbox, only: [ :show, :update ] do
      post :generate
    end
    resources :api_tokens, only: [ :index, :create, :destroy ]
    resources :agentic_reviewers, only: [ :index, :new, :create, :edit, :update ] do
      member do
        post :disable
        post :enable
      end
      resources :tokens, only: [ :create, :destroy ], controller: "agentic_reviewer_tokens"
    end
    resources :saved_search_preferences, only: [ :create ] do
      post :set_default, on: :collection
    end

    resources :teams, only: [ :index, :show, :create, :update, :destroy ] do
      resources :team_members, only: [ :update, :destroy ]
      resources :invitations, only: [ :create, :destroy ], module: :teams
      resources :saved_searches, except: :show, module: :teams
    end
    resources :invitations, only: [] do
      member do
        post :accept
        post :decline
      end
    end

    resource :username, only: [ :update ]
    resource :preferences, only: [ :update ]
    patch "password/current", to: "passwords#update_current", as: :update_current_password
    resources :emails, only: [ :create, :destroy ] do
      post :primary, on: :member
      delete :address, on: :member
    end
    resources :identities, only: [ :destroy ]
    delete "send_auth/:identity_id", to: "send_auth#destroy", as: :send_auth
  end
  get "t/:slug", to: "topics#show", as: :short_topic, format: false,
                 constraints: { slug: /[A-Za-z][A-Za-z0-9._-]*/ }
  resources :agentic_reviews, only: [], controller: "agentic_review_moderations" do
    member do
      post :hide
      post :unhide
    end
  end
  resources :agentic_reviewers, only: [], controller: "agentic_review_moderations" do
    member do
      post :disable
      post :enable
    end
  end

  resources :topics, only: [ :index, :show ] do
    collection do
      get :search
      get :new_topics_count
      get :row_states
    end
    member do
      post :aware
      post :read_all
      post :unread_all
      post :star
      delete :unstar
      post :ignore
      delete :unignore
      get :latest_patchset
      get :message_batch
      get "message_batch/v2/:batch_version", action: :message_batch, as: :versioned_batch
      get :commits_details
      get :related_details
      get :commitfest_details
      get :patchsets_details
      get :agentic_reviews
      get :story
      get :timeline
      get :participants
      get "participants/:person_id", action: :participant, as: :participant
      get :summary, defaults: { format: :json }
      get :messages, defaults: { format: :json }
    end
    resource :slug, only: [ :update, :destroy ], controller: "topic_slugs"
    resource :triage, only: :show, controller: "topic_triages" do
      get "files/:id", action: :file, as: :file
      get "test_patch/:id", action: :test_patch, as: :test_patch
    end
    resource :classification, only: :show, controller: "topic_classifications"
    resource :classification_review, only: :update, controller: "classification_reviews" do
      post :agree
      post :take_llm
      post :revert
    end
    resource :bug_review, only: :update, controller: "bug_reviews" do
      post :agree
      post :group
      post :link
      post :relink
      post :dismiss
      post :unlink
      post :revert
      post :take_llm
    end
  end
  resources :activities, only: [ :index ] do
    post :mark_all_read, on: :collection
    post :read, on: :member
  end
  resources :notes, only: [ :create, :update, :destroy ]
  resources :note_mentions, only: [ :destroy ]

  resources :drafts, only: [ :index, :show, :create, :update, :destroy ] do
    member do
      get  :edit
      get  :confirm
      post :send_now
    end
    resources :attachments, only: [ :show, :create, :destroy ], controller: "draft_attachments"
  end
  namespace :stats do
    root "index#show"
    get "trends/:segment", to: "trends#show", as: :trend, constraints: { segment: /releases|years|cycles/ }
    get "lists", to: "lists#volume", as: :lists
    get "lists/newcomers", to: "lists#newcomers", as: :lists_newcomers
    get "lists/regulars", to: "lists#regulars", as: :lists_regulars
    # one controller per period kind; the kind is a route default, the key
    # is the major, the year, or the cycle's start year
    { "releases" => [ "release", /\d+/ ], "years" => [ "year", /\d{4}/ ], "cycles" => [ "cycle", /\d{4}/ ] }.each do |segment, (kind, pattern)|
      opts = { defaults: { kind: kind }, constraints: { key: pattern } }
      get "#{segment}/:key", to: "periods#overview", as: kind, **opts
      get "#{segment}/:key/pulse", to: "periods#pulse", as: "#{kind}_pulse", **opts
      get "#{segment}/:key/people", to: "periods#people", as: "#{kind}_people", **opts
      get "#{segment}/:key/companies", to: "periods#companies", as: "#{kind}_companies", **opts
      get "#{segment}/:key/committers", to: "periods#committers", as: "#{kind}_committers", **opts
      get "#{segment}/:key/person/*email", to: "periods#person", as: "#{kind}_person", format: false, **opts
    end
  end

  # Reports
  get "reports", to: "reports#index", as: :reports
  get "reports/weekly/:year/:week", to: "reports#show", defaults: { period_type: "weekly" }, as: :weekly_report
  get "reports/monthly/:year/:month", to: "reports#show", defaults: { period_type: "monthly" }, as: :monthly_report

  # CI orchestration
  get "ci", to: "ci#index", as: :ci
  get "ci/branches", to: "ci#branches", as: :ci_branches
  get "ci/topics/:id", to: "ci#topic", as: :ci_topic
  get "ci/stats", to: "ci#stats", as: :ci_stats

  # Help pages
  resources :help, only: [ :index, :show ], param: :slug
  get "api/docs", to: "api_docs#show", as: :api_docs

  # must precede the person/*email glob - it would otherwise swallow /commits
  # into the email itself
  get "person/*email/commits/contributions/:year", to: "person_commits#contributions", as: :person_commit_contributions, format: false
  get "person/*email/commits/activity/:date", to: "person_commits#daily_activity", as: :person_commit_activity, format: false
  get "person/*email/commits/activity/month/:year/:month", to: "person_commits#monthly_activity", as: :person_commit_monthly_activity, format: false
  get "person/*email/commits/activity/week/:year/:week", to: "person_commits#weekly_activity", as: :person_commit_weekly_activity, format: false
  get "person/*email/commits", to: "person_commits#show", as: :person_commits, format: false
  get "person/*email/contributions/:year", to: "people#contributions", as: :person_contributions, format: false
  get "person/*email/activity/:date", to: "people#daily_activity", as: :person_activity, format: false
  get "person/*email/activity/month/:year/:month", to: "people#monthly_activity", as: :person_monthly_activity, format: false
  get "person/*email/activity/week/:year/:week", to: "people#weekly_activity", as: :person_weekly_activity, format: false
  get "person/*email", to: "people#show", as: :person, format: false
  get "people/*email", to: redirect { |params, _req| Rails.application.routes.url_helpers.person_path(params[:email]) }, format: false

  get "team/:name/commits/contributions/:year", to: "team_commits#contributions", as: :team_commit_contributions
  get "team/:name/commits/activity/:date", to: "team_commits#daily_activity", as: :team_commit_activity
  get "team/:name/commits/activity/month/:year/:month", to: "team_commits#monthly_activity", as: :team_commit_monthly_activity
  get "team/:name/commits/activity/week/:year/:week", to: "team_commits#weekly_activity", as: :team_commit_weekly_activity
  get "team/:name/commits", to: "team_commits#show", as: :team_commits
  get "team/:name/contributions/:year", to: "teams_profile#contributions", as: :team_contributions
  get "team/:name/activity/:date", to: "teams_profile#daily_activity", as: :team_activity
  get "team/:name/activity/month/:year/:month", to: "teams_profile#monthly_activity", as: :team_monthly_activity
  get "team/:name/activity/week/:year/:week", to: "teams_profile#weekly_activity", as: :team_weekly_activity
  get "team/:name", to: "teams_profile#show", as: :team_profile

  # Authentication
  resource :session, only: [ :new, :create, :destroy ]
  resource :registration, only: [ :new, :create ]
  get "/registration/resend", to: redirect("/registration/new")
  get "/verify", to: "verifications#show", as: :verification
  post "/verify", to: "verifications#create"
  delete "/verify", to: "verifications#destroy"
  resource :password, only: [ :new, :create, :edit, :update ]

  # OmniAuth callbacks
  get "/auth/:provider/callback", to: "omniauth_callbacks#google_oauth2"
  get "/auth/failure", to: "omniauth_callbacks#failure"

  post "messages/:id/read", to: "messages#read", as: :read_message
  get "messages/:id/content", to: "messages#content", as: :message_content
  get "messages/:id/patchset", to: "messages#patchset", as: :message_patchset
  resources :attachments, only: [ :show ] do
    get :content, on: :member
  end

  if Rails.env.development?
    mount LetterOpenerWeb::Engine, at: "/letter_opener"
  end
end
