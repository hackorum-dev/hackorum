class BugsController < ApplicationController
  TABS = %w[threads statistics changes clusters].freeze
  SEARCH_LIMIT = 10

  crawl_hints nofollow: true

  before_action :require_authentication, only: %i[threads groups]
  before_action :load_scope, only: %i[index random]

  def index
    @dashboard = Bugs::Dashboard.new(@scope)
    @tab = params[:tab].presence_in(TABS) || "threads"
    @held_count = held_count if @visibility.admin?
    @clusters = @dashboard.clusters
    everything = Bugs::Dashboard.new(@visibility.states)
    @version_options = everything.versions(all: true).map(&:first)
    @group_options = group_options(everything)
    load_tab
  end

  def random
    state = @scope.where(human: false).includes(:topic).order(Arel.sql("random()")).first
    if state
      redirect_to helpers.bug_triage_path(state.topic)
    else
      redirect_to bugs_path(@filter.to_h), notice: "No unchecked bug matches these filters"
    end
  end

  def changes
    @visibility = Bugs::Visibility.new(current_user)
    @edits = @visibility.edits.includes(:user, :topic).order(id: :desc).page(params[:page]).per(100)
  end

  def threads
    q = params[:q].to_s.strip
    return render(json: []) if q.blank?

    id = Bugs::TopicRef.id(q)
    scope = Bugs::Visibility.new(current_user).states.joins(:topic).where(topics: { merged_into_topic_id: nil })
      .where("topics.title ILIKE :like OR bug_states.topic_id = :id", like: like(q), id:)
    exclude = params[:exclude].to_s[/\A\d+\z/]
    scope = scope.where.not(topic_id: exclude) if exclude
    order = [ "topics.created_at DESC", "topics.id DESC" ]
    order.unshift(BugState.sanitize_sql_array([ "bug_states.topic_id = ? DESC", id ])) if id
    rows = scope.order(Arel.sql(order.join(", "))).limit(SEARCH_LIMIT)
      .pluck("bug_states.topic_id", "topics.title", "bug_states.verdict")
    render json: rows.map { |id, title, verdict| { id:, title:, verdict: } }
  end

  def groups
    q = params[:q].to_s.strip
    return render(json: [ { id: nil, name: "No group" } ]) if q.blank?

    rows = FeatureGroup.live.where(category: false).includes(:parent).where("name ILIKE ?", like(q)).order(:name, :id).limit(SEARCH_LIMIT)
    rows = rows.where(area: true) if params[:area].present?
    render json: rows.map { |g| { id: g.id, name: g.name, slug: g.slug, label: g.display_name } }
  end

  private

  def group_options(dashboard)
    categories = dashboard.categories.filter_map(&:first)
    areas = dashboard.groups.filter_map(&:first)
    children = FeatureGroup.live.includes(:parent).where(area: false).where.not(parent_id: nil)
      .where(id: FeatureGroupTopic.where(topic_id: @visibility.states.select(:topic_id)).select(:feature_group_id))
    categories.map { |c| [ "#{c.name} (category)", c.slug ] } + areas.map { |a| [ a.display_name, a.slug ] } +
      children.map { |g| [ g.display_name, g.slug ] }.sort
  end

  def like(q)
    "%#{ActiveRecord::Base.sanitize_sql_like(q)}%"
  end

  def load_scope
    @visibility = Bugs::Visibility.new(current_user)
    @filter = Bugs::Filter.new(params)
    @scope = @filter.apply(@visibility.states)
  end

  def load_tab
    case @tab
    when "statistics"
      @timeline = Bugs::Timeline.new(@visibility)
      @groups = @dashboard.groups
      @categories = @dashboard.categories
    when "threads"
      @states = Bugs::Closure.join(@scope).includes(:topic)
        .select("bug_states.*", "(#{Bugs::Closure.state_sql}) AS closure_state",
                "(#{Bugs::Closure.step_sql}) AS furthest_step", "bt.reported_at AS reported_at")
        .order(Arel.sql("bug_states.edited_at DESC NULLS LAST, bug_states.topic_id DESC"))
        .page(params[:page]).per(50)
      @state_groups = state_groups(@states)
      @agentic_summaries = AgenticReviews::TopicSummaries.load(@states.map(&:topic_id))
    when "changes"
      @edits = @visibility.edits.includes(:user, :topic).order(id: :desc).limit(50)
    when "clusters"
      @cluster_topics = Topic.where(id: @clusters.flat_map { |c| c.first(4) }).index_by(&:id)
      @fix_together = Bugs::Filter.new(@filter.with("relation" => "fix_together")).apply(@visibility.states).count
    end
  end

  def state_groups(states)
    FeatureGroupTopic.where(topic_id: states.map(&:topic_id)).includes(feature_group: :merged_into)
      .to_h { |fgt| [ fgt.topic_id, fgt.feature_group&.surviving ] }
  end

  def held_count
    @visibility.states.where(topic_id: TriageHold.active.select(:topic_id)).count
  end
end
