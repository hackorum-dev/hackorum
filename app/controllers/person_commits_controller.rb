class PersonCommitsController < ApplicationController
  include PersonProfileScope
  include ProfilePeriodActions
  include ProfileCommitActivity

  crawl_hints nofollow: true, only: %w[contributions daily_activity monthly_activity weekly_activity]

  def show
    render_activity_period(default_activity_period)
  end
end
