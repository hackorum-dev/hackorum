class TopicTriagesController < ApplicationController
  before_action :set_topic

  def show
    @visibility = Triage::Visibility.new(@topic, current_user)
    @run = @visibility.page_run(params[:run])
    return render_404 unless @run

    @page = Triage::Page.new(@topic, @run, @visibility)
    @current = @visibility.page_run if params[:run].present?
    return unless @visibility.admin?

    @public_ids = public_ids
    @hold = Triage::Holds.active(@topic.id)
    @commit_links = CommitTopic.triage.where(topic_id: @topic.id).includes(:commit).order(:id)
  end

  def file
    file = TriageFile.select(:id, :triage_run_id, :name).find_by(id: params[:id].to_s[/\A\d+\z/])
    return render_404 unless Triage::Visibility.new(@topic, current_user).file_visible?(file)

    response.headers["Cache-Control"] = "private, no-store"
    send_data TriageFile.where(id: file.id).pick(:body), type: "text/plain; charset=utf-8", disposition: "attachment", filename: File.basename(file.name)
  end

  private

  def set_topic
    @topic = Topic.find(params[:topic_id])
    return unless @topic.merged?

    target = @topic.final_topic
    run = params[:run].presence if params[:run].is_a?(String)
    location = action_name == "file" ? file_topic_triage_path(target, params[:id]) : topic_triage_path(target, run:)
    redirect_to location, status: :moved_permanently
  end

  def public_ids
    page = Triage::Page.new(@topic, @run, Triage::Visibility.new(@topic, nil))
    { files: page.files.map { |e| e[:file].id }, links: page.links.map { |l| l[:topic].id }, related: page.related.map { |r| r[:topic].id } }
  end
end
