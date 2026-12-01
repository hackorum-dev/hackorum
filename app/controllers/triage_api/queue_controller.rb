module TriageApi
  class QueueController < BaseController
    def show
      render json: ::Triage::Queue.counts
    end
  end
end
