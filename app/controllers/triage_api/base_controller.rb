module TriageApi
  class BaseController < LineageApi::BaseController
    rescue_from ::Triage::Claims::Conflict do |e|
      render json: { error: e.message }, status: :conflict
    end

    rescue_from ::Triage::Claims::NotReady do |e|
      render json: { error: e.message }, status: :service_unavailable
    end
  end
end
