# frozen_string_literal: true

module Settings
  class BaseController < ApplicationController
    before_action :require_authentication
    layout "settings"

    helper_method :active_settings_section

    private

    def require_agentic_reviews_feature
      return if current_user.has_feature?(:agentic_reviews)
      redirect_to settings_root_path, alert: "Not authorized."
    end

    def require_agentic_reviewers_access
      return if current_user.agentic_reviewers_access?
      redirect_to settings_root_path, alert: "Not authorized."
    end

    def agentic_reviewer_scope
      current_user.admin? ? AgenticReviewer.all : current_user.agentic_reviewers
    end

    def own_agentic_reviewer_scope
      current_user.agentic_reviewers
    end

    def own_reviewer? = @reviewer.user_id == current_user.id

    def active_settings_section
      :account
    end
  end
end
