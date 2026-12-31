# frozen_string_literal: true

class WebDatabaseBudget
  TOTAL = 8.0
  STATEMENT = 5.0
  WORKERS = %r{\A/api/(?:lineage|classify|triage)(?:/|\z)}
  READ = "This page took too long to load. Try again later."
  WRITE = "This request timed out. The change may have taken effect. Check its status before doing anything else."
  BUSY = "These stats are being calculated. Try again later."

  class Expired < StandardError; end
  class Busy < StandardError; end

  def self.current = ActiveSupport::IsolatedExecutionState[self]

  def self.limited
    budget = current
    return yield unless budget

    previous = budget.paused
    budget.paused = false
    yield
  ensure
    budget.paused = previous if budget
  end

  def self.authorized
    budget = current
    return yield unless budget

    budget.authorized { yield }
  end

  # The checks can be inside the transaction whose commit must remain exempt.
  def self.write_scope
    budget = current
    previous = budget&.paused
    writes = budget&.model_writes
    budget.model_writes = false if budget
    yield -> { budget.paused = true if budget }
  ensure
    budget.paused = previous if budget
    budget.model_writes = writes if budget
  end

  class Limit
    attr_reader :expired
    attr_accessor :paused, :model_writes, :authenticated_api

    def used = TOTAL - @remaining

    def mark_write(transaction)
      (@writes ||= Set.new) << transaction
    end

    def committing_write?(transaction)
      @writes&.delete?(transaction)
    end

    def initialize(api)
      @lock = Monitor.new
      @remaining = TOTAL
      @statement = STATEMENT
      configured = Rails.configuration.x.api_statement_timeout_ms.to_i
      @statement = [ @statement, configured / 1000.0 ].min if api && configured.positive?
    end

    def authorized
      previous = paused
      self.paused = true
      yield
    ensure
      self.paused = previous
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def expire!
      @expired ||= now
      raise Expired
    end

    def measure(raw, sql)
      @lock.synchronize { run(raw, sql) { yield } }
    end

    private

    def run(raw, sql)
      if expired
        raise Expired unless sql.match?(/\AROLLBACK/i)
        return cleanup(raw) { yield }
      end
      return yield if authenticated_api
      if paused
        begin
          return yield
        rescue PG::QueryCanceled, ActiveRecord::QueryCanceled
          expire!
        end
      end

      started = now
      begin
        if sql.match?(/\A(?:BEGIN|ROLLBACK|SAVEPOINT|RELEASE SAVEPOINT)\b/i)
          yield
        else
          timed(raw, started) { yield }
        end
      rescue PG::QueryCanceled, ActiveRecord::QueryCanceled
        expire!
      ensure
        @remaining -= now - started
        expire! if @remaining <= 0
      end
    end

    def cleanup(raw, &block)
      left = 1 - (now - expired)
      raise Expired if left <= 0
      Timeout.timeout(left, Expired, &block)
    rescue StandardError
      raw.finish unless raw.finished?
      raise
    end

    UNITS = { "ms" => 1, "s" => 1000, "min" => 60000, "h" => 3600000, "d" => 86400000 }.freeze

    def timed(raw, started)
      previous = raw.exec("SHOW statement_timeout") { |r| r.getvalue(0, 0) }
      ms = ([ @remaining - (now - started), @statement ].min * 1000).floor
      expire! if ms < 1
      local = raw.transaction_status == PG::PQTRANS_INTRANS
      prefix = local ? "SET LOCAL statement_timeout = " : "SET statement_timeout = "
      # PostgreSQL prints this setting in whole units.
      existing = previous.to_i * UNITS.fetch(previous[/[a-z]+/], 1)
      return yield if existing.positive? && existing <= ms

      raw.exec(prefix + ms.to_s).clear
      begin
        yield
      rescue PG::QueryCanceled, ActiveRecord::QueryCanceled
        expire!
      ensure
        @expired ||= now if now - started >= @remaining
        unless raw.finished? || raw.transaction_status == PG::PQTRANS_INERROR || (local && raw.transaction_status == PG::PQTRANS_IDLE)
          begin
            restore = -> { raw.exec(prefix + raw.escape_literal(previous)).clear }
            expired ? cleanup(raw) { restore.call } : restore.call
          rescue PG::Error
            raw.finish unless raw.finished?
            raise
          end
        end
      end
    end
  end

  # A save callback ends before the outer commit and after_commit callbacks.
  module Transactions
    def commit_transaction
      budget = WebDatabaseBudget.current
      return super unless budget&.committing_write?(current_transaction)

      # A released savepoint transfers its callbacks to the parent.
      budget.authorized { super }.tap do
        budget.mark_write(current_transaction) if current_transaction.open?
      end
    end
  end

  module Adapter
    private

    def perform_query(raw, sql, ...)
      budget = WebDatabaseBudget.current
      return super unless budget

      budget.measure(raw, sql) { super }
    end
  end

  def initialize(app)
    @app = app
  end

  def call(env)
    path = env["PATH_INFO"].to_s.b
    return @app.call(env) if WORKERS.match?(path)

    api = ApiExceptionsApp::API_PATH.match?(path)
    limit = Limit.new(api)
    previous = self.class.current
    begin
      ActiveSupport::IsolatedExecutionState[self.class] = limit
      response = @app.call(env)
      return response unless limit.expired

      response.last.close if response.last.respond_to?(:close)
      failure(env, api)
    rescue StandardError => error
      raise unless limit.expired || error.is_a?(Expired) || error.is_a?(Busy)

      failure(env, api, busy: !limit.expired && error.is_a?(Busy))
    ensure
      ActiveSupport::IsolatedExecutionState[self.class] = previous
    end
  end

  private

  def failure(env, api, busy: false)
    req = ActionDispatch::Request.new(env)
    Rails.logger.warn("Database limit #{busy ? 'busy' : 'timeout'} path=#{req.path_info.dump} used=#{self.class.current.used.round(3)}s")
    headers = { "cache-control" => "no-store", "x-hackorum-limit" => busy ? "busy" : "timeout" }
    if api
      error = { code: "query_too_expensive", message: "The query is too expensive to run, narrow it down" }
      return [ 400, headers.merge("content-type" => "application/json"), [ { error: error }.to_json ] ]
    end

    params = req.path_parameters
    action = params[:action]
    # BotGuard can time out before routing.
    if action.nil?
      action = case req.path_info
      when %r{\A/auth/[^/]+/callback(?:[./]|\z)} then "google_oauth2"
      when %r{\A/activities/[^/]+/read(?:[./]|\z)} then "read"
      when %r{\A/topics/(search|new_topics_count)(?:[./]|\z)} then Regexp.last_match(1)
      end
    end
    write = !(req.get? || req.head?) || %w[read google_oauth2].include?(action)
    message = busy ? BUSY : (write ? WRITE : READ)
    message += " Try fewer terms or a narrower search." if action == "search" ||
        (action == "new_topics_count" && req.query_parameters.slice("q", "saved_search_id").values.any?(&:present?))
    headers["x-hackorum-message"] = message
    default_json = %r{\A/(?:topics/[^/]+/(?:summary|messages)|dashboard/bugs/(?:threads|groups))/?\z}
    if req.format.json? || (params.empty? && default_json.match?(req.path_info))
      headers["content-type"] = "application/json"
      message = { error: message }.to_json
    else
      headers["content-type"] = "text/plain; charset=utf-8"
    end
    [ 503, headers, [ message ] ]
  end
end
