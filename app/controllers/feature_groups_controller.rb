class FeatureGroupsController < ApplicationController
  def show
    group = FeatureGroup.find_by(slug: params[:slug])
    return render_not_found unless group
    return redirect_to(feature_group_path(group.surviving.slug), status: :moved_permanently) if group.merged_into_id
    return redirect_to(feature_dashboard_path(node: group.slug), status: :found) if group.category?

    @group = group
    @crumbs = [ group.category_node, group.area_node ].compact.uniq - [ group ]
    @page = FeatureStats::Page.new(group, user: current_user)
    @cycle = @page.cycle
    @tab = params[:tab].presence_in(FeatureStats::Page::TABS) || "all"
    @sort = params[:sort].presence_in(FeatureStats::Page::SORTS.keys) || "last"
    @dir = params[:dir] == "asc" ? "asc" : "desc"
    @wip_sort = params[:wip].presence_in(FeatureStats::Page::WIP_SORTS) || "people"
    @all_bugs = params[:bugs] == "all"
    @kpis = @page.kpis
    @threads = @page.threads(tab: @tab, sort: @sort, dir: @dir, page: params[:page])
    @details = @page.thread_details(@threads.to_a)
    @tab_counts = @page.tab_counts
    @endorsers = helpers.feature_group_endorsers(group)
  end

  private

  def render_not_found
    render file: Rails.public_path.join("404.html"), status: :not_found, layout: false
  end
end
