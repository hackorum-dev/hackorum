# frozen_string_literal: true

class Admin::TriageRunsController < Admin::BaseController
  PER_PAGE = 50
  LOG_TAIL = 20_000
  LOGS = %w[logs/agent-events.txt logs/agent-stderr.txt].freeze
  SORTS = { "duration" => "duration_s DESC NULLS LAST, id DESC", "tokens" => "input_tokens DESC NULLS LAST, id DESC" }.freeze
  WAITING_PER_PAGE = 100
  HELD_FILTERS = %w[security none].freeze

  def active_admin_section
    :triage_runs
  end

  def index
    @sort = SORTS.key?(params[:sort]) ? params[:sort] : nil
    @status = TriageRun::STATUSES.include?(params[:status]) ? params[:status] : nil
    @phase = TriageRun::PHASES.include?(params[:phase]) ? params[:phase] : nil
    @held = HELD_FILTERS.include?(params[:held]) ? params[:held] : nil
    @kind_counts = TriageRun.where.not(failure_kind: nil).group(:failure_kind).count
    @kind = @kind_counts.key?(params[:kind]) ? params[:kind] : nil

    runs = TriageRun.without_result.includes(:topic)
    runs = runs.where(status: @status) if @status
    runs = runs.where(phase: @phase) if @phase
    runs = runs.where(held: @held == "none" ? nil : @held) if @held
    runs = runs.where(failure_kind: @kind) if @kind
    @runs = runs.order(@sort ? Arel.sql(SORTS[@sort]) : { created_at: :desc, id: :desc }).page(page_param).per(PER_PAGE)

    @status_counts = TriageRun.group(:status).count
    @held_counts = TriageRun.where.not(held: nil).group(:held).count
    @queue_counts = Triage::Queue.counts
    @waiting = waiting_page(page_param(:waiting_page))
    @bug_makers = WikiEdit.bug_makers(@waiting.map(&:id))
    @totals = TriageRun.pick(Arel.sql("sum(input_tokens), sum(cached_input_tokens), sum(output_tokens), avg(duration_s)"))
  end

  def queue_topic
    back = admin_triage_runs_path(waiting_page: params[:waiting_page].to_s[/\A\d+\z/])
    Triage::Queue.requeue!(Topic.find(params[:topic_id]), by: current_user)
    redirect_to back, notice: "Thread queued"
  rescue ArgumentError => e
    redirect_to back, alert: e.message
  end

  def show
    @run = TriageRun.includes(:topic, :checks).find(params[:id])
    @topic = @run.topic
    @page = Triage::Page.new(@topic, @run, Triage::Visibility.new(@topic, current_user))
    @tags = Triage::Ingestor.tags_for(@run)
    @files = @run.files.select(:id, :name, :kind, :byte_size).order(:name)
    @logs = LOGS.filter_map do |name|
      body = @run.files.where(name:).pick(:body)
      [ name, log_tail(body) ] if body
    end
    @hold = Triage::Holds.active(@topic.id)
  end

  def requeue
    run = TriageRun.includes(:topic).find(params[:id])
    Triage::Queue.requeue!(run.topic, by: current_user)
    redirect_to admin_triage_run_path(run), notice: "Thread re-queued"
  rescue ArgumentError => e
    redirect_to admin_triage_run_path(run), alert: e.message
  end

  private

  # the last page can go away while its threads are queued
  def waiting_page(number)
    page = Triage::Queue.waiting_for_admin.page(number).per(WAITING_PER_PAGE)
    page.out_of_range? && page.total_pages.positive? ? page.page(page.total_pages).per(WAITING_PER_PAGE) : page
  end

  def log_tail(body)
    tail = body.to_s.b.last(LOG_TAIL).force_encoding(Encoding::UTF_8).scrub
    body.bytesize > LOG_TAIL ? "...\n#{tail}" : tail
  end
end
