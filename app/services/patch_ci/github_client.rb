require "net/http"
require "json"

module PatchCi
  class GithubClient
    Error = Class.new(StandardError)

    PER_PAGE = 100
    MAX_PAGES = 5
    FILTERED_LIMIT = 1000
    IN_FLIGHT = %w[queued in_progress requested waiting pending].freeze

    Run = Struct.new(:id, :attempt, :branch, :status, :conclusion, :head_sha,
                     :queued_at, :started_at, :completed_at, keyword_init: true) do
      def in_flight?
        IN_FLIGHT.include?(status)
      end

      def completed?
        status == "completed"
      end
    end

    def initialize(repo:, token: ENV["HACKORUM_GITHUB_TOKEN"])
      raise Error, "HACKORUM_GITHUB_TOKEN is not set" if token.to_s.empty?
      @repo = repo
      @token = token
    end

    # Newest eligible runs, not full history. Excluded runs do not use slots.
    # Budget checks also reserve slots for rows missing from a short response.
    def runs(status: nil, pages: MAX_PAGES)
      return [] unless pages.positive?
      read_runs(status: status, limit: pages * PER_PAGE).first
    end

    def in_flight_count(now: Time.current)
      cutoff = now - Config::GHOST_RUN_HOURS.hours
      IN_FLIGHT.sum do |state|
        observed, missing = read_runs(status: state)
        observed.count { |run| !ghost?(run, cutoff) } + missing
      end
    end

    private

    def read_runs(status:, limit: nil)
      all = []
      raw_count = 0
      page = 1
      loop do
        batch, raw_size, total = fetch_page(page, status: status)
        unless limit || (total.is_a?(Integer) && total >= 0)
          raise Error, "workflow run query has no usable total_count"
        end
        raw_count += raw_size
        all.concat(batch)
        return [ all.first(limit), 0 ] if limit && all.size >= limit
        if raw_size < PER_PAGE
          missing = limit ? 0 : [ total - raw_count, 0 ].max
          return [ all, missing ]
        end
        if status && raw_count >= FILTERED_LIMIT
          return [ all, 0 ] if raw_count == total
          raise Error, "workflow run query truncated at #{FILTERED_LIMIT} results"
        end
        page += 1
      end
    end

    def ghost?(run, cutoff)
      run.queued_at.present? && Time.zone.parse(run.queued_at) < cutoff
    end

    def fetch_page(page, status: nil)
      uri = URI("https://api.github.com/repos/#{@repo}/actions/runs")
      # An event filter caps GitHub searches at 1000 raw runs. Keep ingestion
      # unfiltered so excluded runs cannot hide the eligible window.
      params = { per_page: PER_PAGE, page: page }
      params[:status] = status if status
      uri.query = URI.encode_www_form(params)

      response = get(uri)
      unless response.is_a?(Net::HTTPSuccess)
        raise Error, "GET #{uri} -> #{response.code}: #{response.body.to_s.slice(0, 300)}"
      end

      body = JSON.parse(response.body)
      runs = body["workflow_runs"] if body.is_a?(Hash)
      unless runs.is_a?(Array) && runs.size <= PER_PAGE && runs.all? { |raw| raw.is_a?(Hash) }
        raise Error, "GET #{uri} -> 200 but no usable workflow_runs array"
      end

      kept = runs.select { |raw| eligible?(raw) }
      [ kept.map { |raw| to_run(raw) }, runs.size, body["total_count"] ]
    rescue JSON::ParserError => e
      raise Error, "unparseable response: #{e.message}"
    end

    def eligible?(raw)
      origin = raw["head_repository"]
      name = origin["full_name"] if origin.is_a?(Hash)
      raw["event"] == "push" && name.is_a?(String) && name.casecmp?(@repo) &&
        raw["head_branch"] != Config::SLUG_SYNC_BRANCH
    end

    def get(uri)
      request = Net::HTTP::Get.new(uri)
      request["Authorization"] = "Bearer #{@token}"
      request["Accept"] = "application/vnd.github+json"
      request["X-GitHub-Api-Version"] = "2022-11-28"
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 10, read_timeout: 30) do |http|
        http.request(request)
      end
    rescue Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError => e
      raise Error, "GET #{uri} failed: #{e.message}"
    end

    def to_run(raw)
      Run.new(
        id: raw["id"],
        attempt: raw["run_attempt"] || 1,
        branch: raw["head_branch"],
        status: raw["status"],
        conclusion: raw["conclusion"],
        head_sha: raw["head_sha"],
        queued_at: raw["created_at"],
        started_at: raw["run_started_at"],
        completed_at: (raw["updated_at"] if raw["status"] == "completed")
      )
    end
  end
end
