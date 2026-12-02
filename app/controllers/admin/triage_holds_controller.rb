# frozen_string_literal: true

class Admin::TriageHoldsController < Admin::BaseController
  def active_admin_section
    :triage_holds
  end

  def index
    @holds = TriageHold.active.includes(:topic, :triage_run).order(created_at: :desc, id: :desc).to_a
    @current_runs = TriageRun.done.latest_for(@holds.map(&:topic_id)).index_by(&:topic_id)
    @dry_count = Triage::Holds.releasable_dry.count
  end

  def release
    decide(:release!, "Hold released, the current triage is published")
  end

  def clear
    decide(:clear!, "Hold cleared as not a security issue")
  end

  private

  def decide(action, notice)
    Triage::Holds.public_send(action, Topic.find(params[:topic_id]), by: current_user)
    redirect_to admin_triage_holds_path, notice:
  rescue ArgumentError => e
    redirect_to admin_triage_holds_path, alert: e.message
  end
end
