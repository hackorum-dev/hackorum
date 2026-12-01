module TriageApi
  class TopicsController < BaseController
    def bundle
      topic = Topic.active.find_by(id: params[:id])
      return render json: { error: "topic not found" }, status: :not_found unless topic

      send_file ::Triage::Claims.preview_tar(topic), type: "application/gzip", filename: "preview-#{topic.id}.tar.gz"
    end
  end
end
