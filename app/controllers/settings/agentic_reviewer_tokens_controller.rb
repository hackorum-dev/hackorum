# frozen_string_literal: true

module Settings
  class AgenticReviewerTokensController < Settings::BaseController
    before_action :require_agentic_reviewers_access, only: :destroy
    before_action :require_agentic_reviews_feature, only: :create
    before_action :load_reviewer, only: :destroy
    before_action :load_own_reviewer, only: :create

    def create
      unless valid_expiry?
        return redirect_to settings_agentic_reviewers_path, alert: "Unknown expiry."
      end

      change_access(feature: :agentic_reviews) do |authorized|
        @reviewer.lock!
        if @reviewer.api_tokens.active.count < ApiToken::MAX_PER_USER
          allow_change!(:token_change_times, authorized)
          @token, @raw_token = ApiToken.issue!(user: @reviewer.user, name: params[:name].to_s.strip,
                                               expires_at: expires_at, agentic_reviewer: @reviewer)
          AccessNotice.new(current_user).token_created(@token)
        end
      end
      return redirect_to settings_agentic_reviewers_path, alert: "Too many tokens. Revoke one first." unless @token

      @reviewers = agentic_reviewer_scope.includes(:user).order(:name)
      response.headers["Cache-Control"] = "no-store"
      render "settings/agentic_reviewers/index"
    rescue ActiveRecord::RecordInvalid => e
      redirect_to settings_agentic_reviewers_path, alert: e.record.errors.full_messages.to_sentence
    end

    def destroy
      change_access(admin: !own_reviewer?) do |authorized|
        token = @reviewer.api_tokens.where(revoked_at: nil).find(params[:id])
        authorized.call
        token.revoke!
      end
      redirect_to settings_agentic_reviewers_path, notice: "Token revoked."
    end

    private

    def access_page = settings_agentic_reviewers_path

    def load_own_reviewer
      @reviewer = own_agentic_reviewer_scope.find(params[:agentic_reviewer_id])
    end

    def load_reviewer
      @reviewer = agentic_reviewer_scope.find(params[:agentic_reviewer_id])
    end

    def valid_expiry?
      params[:expires_in].blank? || ApiTokensController::EXPIRY_DAYS.key?(params[:expires_in].to_s)
    end

    def expires_at
      ApiTokensController::EXPIRY_DAYS[params[:expires_in].to_s]&.days&.from_now
    end

    def active_settings_section
      :agentic_reviewers
    end
  end
end
