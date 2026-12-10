module TriageFrameLoader
  extend ActiveSupport::Concern

  included do
    helper_method :patch_text
  end

  private

  def load_triage_frame(run_param = nil)
    @visibility = Triage::Visibility.new(@topic, current_user)
    @run = @visibility.page_run(run_param)
    return false unless @run

    @page = Triage::Page.new(@topic, @run, @visibility)
    @current = @visibility.page_run if run_param.present?
    @facts_visible = Bugs::Visibility.new(current_user).topic_visible?(@topic.id)
    @facts = BugThread.find_by(topic_id: @topic.id) if @facts_visible
    @commitfest_patches = CommitfestPatch.where(id: CommitfestPatchTopic.where(topic_id: @topic.id).select(:commitfest_patch_id)).order(:external_id).to_a
    load_review unless @current && @current != @run
    load_admin_extras if @visibility.admin?
    true
  end

  def load_review
    @bug_visibility = Bugs::Visibility.new(current_user)
    return unless @facts_visible

    @bug_state = BugState.find_by(topic_id: @topic.id)
    return unless @bug_state

    @classification_state = ClassificationState.find_by(topic_id: @topic.id)
    @bug_edits = @bug_visibility.edits.where(topic_id: @topic.id).includes(:user).order(id: :desc).to_a
    @history_edits = @bug_edits
    @endorsers = helpers.bug_endorsers(@bug_state)
    @llm_values = Bugs::Values.from_run(@bug_state.triage_run) if @bug_state.llm_differs && @bug_state.triage_run
    @group = FeatureGroupTopic.find_by(topic_id: @topic.id)&.feature_group&.surviving
    @suggestions = Bugs::Suggestions.for(@topic, @bug_visibility)
    @link_adders = link_adders
  end

  def link_adders
    @bug_edits.select { |e| e.kind == "link_add" && e.user }.reverse.to_h { |e| [ e.diff["other_topic_id"], e.user ] }
  end

  def load_admin_extras
    @public_ids = public_ids
    @hold = Triage::Holds.active(@topic.id)
    @commit_links = CommitTopic.triage.where(topic_id: @topic.id).includes(:commit).order(:id)
  end

  def public_ids
    page = Triage::Page.new(@topic, @run, Triage::Visibility.new(@topic, nil))
    { files: page.files.map { |e| e[:file].id }, links: page.links.map { |l| l[:topic].id }, related: page.related.map { |r| r[:topic].id } }
  end

  def patch_text(file)
    TriageFile.where(id: file.id).pick(:body).to_s.dup.force_encoding("UTF-8").scrub("�")
  end
end
