# frozen_string_literal: true

module Settings
  class AgenticReviewersController < Settings::BaseController
    before_action :require_agentic_reviewers_access, only: %i[index disable]
    before_action :require_agentic_reviews_feature, except: %i[index disable]
    before_action :load_reviewer, only: %i[disable enable]
    before_action :load_own_reviewer, only: %i[edit update]

    def index
      load_reviewers
    end

    def new
      @reviewer = AgenticReviewer.new
      @rows = []
    end

    def create
      @reviewer = current_user.agentic_reviewers.new(reviewer_params)
      @reviewer.category_colors = color_map
      if @reviewer.save
        redirect_to settings_agentic_reviewers_path, notice: "Reviewer created."
      else
        @rows = submitted_rows
        render :new, status: :unprocessable_entity
      end
    end

    def edit
      @rows = @reviewer.category_colors.map { |c, col| { category: c, color: col } }
    end

    def update
      @reviewer.assign_attributes(reviewer_params)
      if @reviewer.valid? && @reviewer.update_category_colors(color_map)
        redirect_to settings_agentic_reviewers_path, notice: "Reviewer updated."
      else
        @rows = submitted_rows
        render :edit, status: :unprocessable_entity
      end
    end

    def disable
      change_access(admin: !own_reviewer?) do |authorized|
        @reviewer.lock!
        authorized.call
        @reviewer.disable!(by: current_user)
      end
      redirect_to settings_agentic_reviewers_path, notice: "Reviewer disabled."
    rescue AgenticReviewer::NotAllowed
      redirect_to settings_agentic_reviewers_path, alert: "Only an admin can change this reviewer."
    end

    def enable
      change_access(admin: !own_reviewer?, feature: :agentic_reviews) do |authorized|
        @reviewer.lock!
        authorized.call
        @reviewer.enable!(by: current_user)
      end
      redirect_to settings_agentic_reviewers_path, notice: "Reviewer enabled."
    rescue AgenticReviewer::NotAllowed
      redirect_to settings_agentic_reviewers_path, alert: "Only an admin can enable this reviewer."
    end

    private

    def access_page = settings_agentic_reviewers_path

    def load_reviewer
      @reviewer = agentic_reviewer_scope.find(params[:id])
    end

    def load_own_reviewer
      @reviewer = own_agentic_reviewer_scope.find(params[:id])
    end

    def load_reviewers
      @reviewers = agentic_reviewer_scope.includes(:user).order(:name)
    end

    def reviewer_params
      params.fetch(:agentic_reviewer, {}).permit(:name, :homepage_url)
    end

    def submitted_rows
      rows = Array(params[:category_colors]).filter_map do |row|
        row = row.respond_to?(:permit) ? row.permit(:category, :color) : nil
        row && { category: row[:category].to_s, color: row[:color].to_s }
      end
      rows
    end

    def color_map
      submitted_rows.each_with_object({}) do |row, map|
        key = row[:category].strip
        map[key] = row[:color] unless key.empty?
      end
    end

    def active_settings_section
      :agentic_reviewers
    end
  end
end
