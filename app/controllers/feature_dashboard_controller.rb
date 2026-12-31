class FeatureDashboardController < ApplicationController
  TABS = (FeatureStats::Dashboard::TABS + %w[changes]).freeze

  crawl_hints nofollow: true

  def index
    return render_not_found unless load_scope

    @tab = params[:tab].presence_in(TABS) || "all"
    @size = params[:size].presence_in(FeatureStats::Dashboard::SIZES)
    @dashboard = FeatureStats::Dashboard.new(cycle: @cycle, node: @node, user: current_user)
    @kpis = @dashboard.kpis
    @boxes = @dashboard.boxes
    @monthly = @dashboard.monthly
    @tab_counts = @dashboard.tab_counts(size: @size)
    @crumbs = [ @node&.category_node, @node&.area_node, @node ].compact.uniq
    @tab == "changes" ? load_changes : load_threads
  end

  def bubbles
    return render_not_found unless load_scope

    @bubbles = FeatureStats::Dashboard.new(cycle: @cycle, node: @node, user: current_user).bubbles
  end

  private

  def load_scope
    @cycles = FeatureStats::Cycles.all
    @cycle = FeatureStats::Cycles.find(params[:cycle]) || @cycles.first
    @node = FeatureGroup.live.find_by(slug: params[:node]) if params[:node].present?
    params[:node].blank? || @node.present?
  end

  def load_threads
    @threads = @dashboard.threads(tab: @tab, page: params[:page], size: @size)
    topic_ids = @threads.map(&:topic_id)
    @agentic_summaries = AgenticReviews::TopicSummaries.load(topic_ids)
    @states = ClassificationState.where(topic_id: topic_ids).index_by(&:topic_id)
    @groups = FeatureGroupTopic.where(topic_id: topic_ids).includes(feature_group: :parent)
                               .index_by(&:topic_id).transform_values(&:feature_group)
    rows = FeatureThreadCyclePerson.where(cycle: @cycle.key, topic_id: topic_ids).order(messages: :desc, person_id: :asc)
    @people = rows.group_by(&:topic_id)
    @persons = Person.where(id: rows.map(&:person_id)).includes(:default_alias).index_by(&:id)
    Person.preload_public_visibility(@persons.values)
  end

  def load_changes
    @changes = @dashboard.recent_changes.includes(:user, :topic, :feature_group)
  end

  def render_not_found
    render file: Rails.public_path.join("404.html"), status: :not_found, layout: false
  end
end
