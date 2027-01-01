class FeatureGroupReviewsController < ApplicationController
  FRAME = "feature-group-edit-modal".freeze
  STALE = "Someone changed this node since you loaded the page. Check the current version and try again.".freeze

  before_action :require_user
  before_action :set_group, except: [ :new, :create ]

  def new
    @level = FeatureGroups::Review::LEVELS.include?(params[:level]) ? params[:level] : "feature"
    @draft = { "level" => @level, "parent_id" => params[:parent_id].to_s[/\A\d+\z/] }
    load_choices
    render_dialog(:ok)
  end

  def create
    Wiki::Limits.check!(current_user)
    created = nil
    FeatureGroup.transaction do
      parent = FeatureGroup.live.find_by(id: params[:parent_id].to_s[/\A\d+\z/])
      created = review.create!(name: params[:name], level: params[:level].to_s, parent:, summary: params[:summary])
    end
    redirect_to feature_group_path(created.slug), notice: "Created"
  rescue FeatureGroups::Review::Invalid, Wiki::Limits::Reached => e
    refuse(e.message, nil)
  end

  def edit
    @draft = {}
    load_choices
    render_dialog(:ok)
  end

  def update
    act("Saved") do
      parent = FeatureGroup.live.find_by(id: params[:parent_id].to_s[/\A\d+\z/])
      review.update!(@group, lock_version:, name: params[:name], summary: params[:summary], parent:,
                     level: params[:level].presence)
    end
  end

  def agree
    act("Agreed") { review.agree!(@group, lock_version:) }
  end

  def revert
    act("Reverted") do
      edit = WikiEdit.domain("tree").find_by(id: params[:edit_id].to_s[/\A\d+\z/], feature_group_id: @group.id)
      review.revert!(edit || raise(FeatureGroups::Review::Invalid, "No such change"), lock_version:)
    end
  end

  private

  def require_user
    return head :unauthorized unless user_signed_in?

    allow_model_writes
  end

  def set_group
    group = FeatureGroup.find_by(slug: params[:feature_group_slug])
    return head :not_found unless group

    @group = group.surviving
  end

  def review
    FeatureGroups::Review.new(user: current_user)
  end

  def lock_version
    params[:lock_version].to_s[/\A\d+\z/] || raise(FeatureGroups::Review::Stale)
  end

  def act(notice)
    Wiki::Limits.check!(current_user)
    yield
    redirect_to feature_group_path(@group.slug), notice: notice
  rescue FeatureGroups::Review::Stale, ActiveRecord::StaleObjectError
    refuse(STALE, @group)
  rescue FeatureGroups::Review::Invalid, Wiki::Limits::Reached => e
    refuse(e.message, @group)
  end

  def refuse(message, group)
    return redirect_to(group ? feature_group_path(group.slug) : feature_groups_path, alert: message) unless turbo_frame_request?

    @group = group&.reload
    @draft = params.permit(:name, :summary, :level, :parent_id).to_h
    load_choices
    flash.now[:alert] = message
    render_dialog(:unprocessable_entity)
  end

  def render_dialog(status)
    @level ||= @draft["level"].presence || (@group && FeatureGroups::Review.level_of(@group)) || "feature"
    render "feature_groups/edit_dialog", status: status, layout: false
  end

  def load_choices
    live = FeatureGroup.live.order(:name)
    @categories = live.where(category: true).to_a
    @areas = live.where(area: true).includes(:parent).to_a
    @edits = @group ? WikiEdit.domain("tree").where(feature_group_id: @group.id).includes(:user).order(id: :desc).to_a : []
    @endorsers = @group ? helpers.feature_group_endorsers(@group) : []
  end
end
