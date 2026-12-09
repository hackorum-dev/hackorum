class TopicTriagesController < ApplicationController
  include TriageFrameLoader

  FRAME = "topic-triage-modal".freeze

  before_action :set_topic

  def show
    return redirect_to_topic(@topic) unless turbo_frame_request?

    render_404 unless load_triage_frame(params[:run])
  end

  def file
    file = TriageFile.select(:id, :triage_run_id, :name).find_by(id: params[:id].to_s[/\A\d+\z/])
    return render_404 unless Triage::Visibility.new(@topic, current_user).file_visible?(file)

    response.headers["Cache-Control"] = "private, no-store"
    send_data TriageFile.where(id: file.id).pick(:body), type: "text/plain; charset=utf-8", disposition: "attachment", filename: download_name(file)
  end

  def test_patch
    file = TriageFile.select(:id, :triage_run_id, :name).find_by(id: params[:id].to_s[/\A\d+\z/])
    return render_404 unless file&.name == "test.patch" && Triage::Visibility.new(@topic, current_user).file_visible?(file)

    response.headers["Cache-Control"] = "private, no-store"
    @file = file
    @text = patch_text(file)
  end

  private

  def download_name(file)
    file.name == "test.patch" ? "triage-#{@topic.id}-test.patch" : File.basename(file.name)
  end

  def set_topic
    @topic = Topic.find(params[:topic_id])
    return unless @topic.merged?

    target = @topic.final_topic
    return redirect_to_topic(target) if action_name == "show" && !turbo_frame_request?

    run = params[:run].presence if params[:run].is_a?(String)
    location =
      case action_name
      when "file" then file_topic_triage_path(target, params[:id])
      when "test_patch" then test_patch_topic_triage_path(target, params[:id])
      else topic_triage_path(target, run:)
      end
    redirect_to location, status: :moved_permanently
  end

  def redirect_to_topic(topic)
    run = params[:run].presence if params[:run].is_a?(String)
    flash.keep
    redirect_to topic_path(topic, triage: run || "open")
  end
end
