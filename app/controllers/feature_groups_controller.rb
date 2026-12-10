class FeatureGroupsController < ApplicationController
  def index
    live = load_stats
    @children = @kids.transform_values { |l| l.select { |g| @stats[g.id][:count].positive? } }
    areas = live.select { |a| a.area? && @stats[a.id][:count].positive? }
    @categories = live.select { |c| c.category? && @stats[c.id][:count].positive? }
    @areas_by_category = areas.group_by(&:parent_id)
    @unsorted = live.select { |g| !g.area? && !g.category? && g.parent_id.nil? && @stats[g.id][:count].positive? }
  end

  def show
    group = FeatureGroup.find_by(slug: params[:slug])
    return render_not_found unless group
    return redirect_to(feature_group_path(group.surviving.slug), status: :moved_permanently) if group.merged_into_id

    @group = group
    @crumbs = [ group.category_node, group.area_node ].compact.uniq - [ group ]
    return show_category if group.category?

    @children = group.area? ? group.children.live.order(:name).to_a : []
    @versions = group.feature_group_versions.order(major: :desc)
    @topics = group.topics.active.order(Arel.sql("topics.last_message_at DESC NULLS LAST"), id: :desc).to_a
    @version_topics = Topic.active.where(id: @versions.flat_map(&:topic_ids)).index_by(&:id)
    @tags = Classify::BotNote.tags_by_topic((@topics.map(&:id) + @version_topics.keys).uniq)
  end

  private

  def show_category
    load_stats
    @areas = @group.children.live.order(:name).to_a
    render :category
  end

  # thread counts and latest activity per live node, rolled up to areas and categories
  def load_stats
    counts = FeatureGroupTopic.joins(:topic).merge(Topic.active)
                              .group(:feature_group_id).pluck(:feature_group_id, Arel.sql("COUNT(*)"), Arel.sql("MAX(topics.last_message_at)"))
    stats = counts.to_h { |id, n, at| [ id, { count: n, latest: at } ] }
    live = FeatureGroup.live.order(:name).to_a
    @kids = live.select(&:parent_id).group_by(&:parent_id)
    @stats = stats
    @stats.default = { count: 0, latest: nil }.freeze
    [ :area?, :category? ].each do |level|
      live.select(&level).each do |node|
        own = [ node.id, *@kids.fetch(node.id, []).map(&:id) ].map { |id| @stats[id] }
        @stats[node.id] = { count: own.sum { |s| s[:count] }, latest: own.filter_map { |s| s[:latest] }.max }
      end
    end
    live
  end

  def render_not_found
    render file: Rails.public_path.join("404.html"), status: :not_found, layout: false
  end
end
