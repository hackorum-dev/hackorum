require "rails_helper"

RSpec.describe PatchCi::GithubClient, :webmock do
  let(:client) { described_class.new(repo: "hackorum-dev/postgres", token: "tok") }
  let(:url) { "https://api.github.com/repos/hackorum-dev/postgres/actions/runs" }

  def run_json(id:, branch:, status:, conclusion: nil, created_at: 1.hour.ago.iso8601)
    {
      id: id, head_branch: branch, run_attempt: 1, status: status,
      event: "push", head_repository: { full_name: "hackorum-dev/postgres" },
      conclusion: conclusion, head_sha: "a" * 40,
      created_at: created_at,
      run_started_at: "2026-07-26T10:01:00Z",
      updated_at: "2026-07-26T10:15:00Z"
    }
  end

  def stub_status(state, workflow_runs)
    stub_request(:get, url).with(query: hash_including("status" => state))
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { total_count: workflow_runs.size, workflow_runs: workflow_runs }.to_json)
  end

  def stub_page(page, rows, status: nil, total: rows.size)
    query = { "per_page" => "100", "page" => page.to_s }
    query["status"] = status if status
    stub_request(:get, url).with(query: query)
      .to_return(status: 200, body: { total_count: total, workflow_runs: rows }.to_json)
  end

  def row(id = 1, **attrs)
    run_json(id: id, branch: "t1_1", status: "queued").merge(attrs)
  end

  it "returns parsed runs" do
    stub_request(:get, url).with(query: hash_including({}))
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { total_count: 1,
                         workflow_runs: [ run_json(id: 7, branch: "t1_1",
                                                   status: "completed", conclusion: "success") ] }.to_json)

    runs = client.runs

    expect(runs.size).to eq(1)
    expect(runs.first.id).to eq(7)
    expect(runs.first.branch).to eq("t1_1")
    expect(runs.first.status).to eq("completed")
    expect(runs.first.conclusion).to eq("success")
  end

  it "follows pagination until a short page" do
    first = (1..100).map { |i| run_json(id: i, branch: "t#{i}_1", status: "completed", conclusion: "success") }
    stub_request(:get, url).with(query: hash_including({ "page" => "1" }))
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { workflow_runs: first }.to_json)
    stub_request(:get, url).with(query: hash_including({ "page" => "2" }))
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { workflow_runs: [ run_json(id: 101, branch: "t101_1", status: "queued") ] }.to_json)

    expect(client.runs.size).to eq(101)
  end

  it "passes status through as a query parameter" do
    stub_status("queued", [ run_json(id: 9, branch: "g", status: "queued") ])

    result = client.runs(status: "queued")

    expect(result.size).to eq(1)
    expect(result.first.status).to eq("queued")
    expect(a_request(:get, url).with(query: hash_including("status" => "queued"))).to have_been_made
  end

  it "counts queued, in_progress, requested, waiting and pending as in flight" do
    stub_status("queued", [ run_json(id: 1, branch: "a", status: "queued") ])
    stub_status("in_progress", [ run_json(id: 2, branch: "b", status: "in_progress") ])
    stub_status("requested", [ run_json(id: 3, branch: "c", status: "requested") ])
    stub_status("waiting", [ run_json(id: 4, branch: "d", status: "waiting") ])
    stub_status("pending", [ run_json(id: 5, branch: "e", status: "pending") ])

    expect(client.in_flight_count).to eq(5)
  end

  it "queries per status instead of paging the full history" do
    stub_status("queued", [])
    stub_status("in_progress", [])
    stub_status("requested", [])
    stub_status("waiting", [])
    stub_status("pending", [])

    client.in_flight_count

    expect(a_request(:get, url).with(query: hash_including("status" => "queued"))).to have_been_made.once
    expect(a_request(:get, url).with(query: hash_including("status" => "in_progress"))).to have_been_made.once
    expect(a_request(:get, url).with(query: { "per_page" => "100", "page" => "1" })).not_to have_been_made
  end

  it "does not count ghost runs github never cleared as in flight" do
    PatchCi::GithubClient::IN_FLIGHT.each { |state| stub_status(state, []) }
    stub_status("queued", [ run_json(id: 1, branch: "a", status: "queued"),
                            run_json(id: 2, branch: "b", status: "queued", created_at: 60.days.ago.iso8601) ])

    expect(client.in_flight_count).to eq(1)
  end

  it "raises on a non-2xx response" do
    stub_request(:get, url).with(query: hash_including({}))
      .to_return(status: 403, body: "forbidden")

    expect { client.runs }.to raise_error(PatchCi::GithubClient::Error, /403/)
  end

  it "raises on a 200 with an unusable body" do
    stub_request(:get, url).with(query: hash_including({}))
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {}.to_json)

    expect { client.runs }.to raise_error(PatchCi::GithubClient::Error, /workflow_runs/)
  end

  it "raises when no token is configured" do
    expect { described_class.new(repo: "x/y", token: nil) }
      .to raise_error(PatchCi::GithubClient::Error, /HACKORUM_GITHUB_TOKEN/)
  end

  it "drops slug sync runs" do
    stub_request(:get, url).with(query: hash_including({}))
      .to_return(status: 200, headers: { "Content-Type" => "application/json" },
                 body: { workflow_runs: [ run_json(id: 1, branch: "t1_1", status: "completed"),
                                          run_json(id: 2, branch: "hackorum-slugs", status: "completed") ] }.to_json)

    expect(client.runs.map(&:id)).to eq([ 1 ])
  end

  it "does not count slug sync runs as in flight" do
    PatchCi::GithubClient::IN_FLIGHT.each { |state| stub_status(state, []) }
    stub_status("queued", [ run_json(id: 2, branch: "hackorum-slugs", status: "queued") ])

    expect(client.in_flight_count).to eq(0)
  end

  it "imports and counts only push runs from the configured head repository" do
    rows = [ row(1), row(2, head_repository: { full_name: "Hackorum-Dev/Postgres" }),
             row(3, event: "pull_request"), row(4, event: "workflow_dispatch"),
             row(5, head_repository: { full_name: "fork/postgres" }),
             row(6, head_repository: nil), row(7, head_repository: {}),
             row(8, head_repository: { full_name: nil }),
             row(9).except(:head_repository), row(10).except(:event),
             row(11, head_repository: { full_name: "hackorum-dev/postgres-other" }),
             row(12, head_repository: { full_name: "" }),
             row(13, head_repository: "hackorum-dev/postgres"),
             row(14, head_repository: { full_name: 42 }),
             row(15, head_branch: "hackorum-slugs") ]
    stub_page(1, rows)
    described_class::IN_FLIGHT.each { |state| stub_status(state, []) }
    stub_status("queued", rows)

    expect(client.runs.map(&:id)).to eq([ 1, 2 ])
    expect(client.in_flight_count).to eq(2)
  end

  it "reads beyond ten excluded pages to fill the eligible ingestion window" do
    (1..11).each do |page|
      rows = Array.new(100) { |i| row((page - 1) * 100 + i, head_branch: "hackorum-slugs") }
      stub_page(page, rows, total: 1300)
    end
    stub_page(12, Array.new(100) { |i| row(1100 + i) }, total: 1300)
    stub_page(13, Array.new(100) { |i| row(1200 + i) }, total: 1300)

    expect(client.runs(pages: 1).map(&:id)).to eq((1100...1200).to_a)
    expect(a_request(:get, url).with(query: hash_including("page" => "13"))).not_to have_been_made
  end

  it "fills a partial eligible page from later pages without exceeding the window" do
    stub_page(1, Array.new(75) { |i| row(i, head_repository: nil) } +
                 Array.new(25) { |i| row(75 + i) }, total: 200)
    stub_page(2, Array.new(100) { |i| row(100 + i) }, total: 200)

    expect(client.runs(pages: 1).map(&:id)).to eq((75...175).to_a)
  end

  it "counts beyond five full pages, including excluded slug sync pages" do
    described_class::IN_FLIGHT.each { |state| stub_status(state, []) }
    (1..6).each do |page|
      rows = Array.new(100) { |i| row((page - 1) * 100 + i, head_branch: "hackorum-slugs") }
      stub_page(page, rows, status: "queued", total: 601)
    end
    stub_page(7, [ row(601) ], status: "queued", total: 601)

    expect(client.in_flight_count).to eq(1)
  end

  it "counts more than the ingestion window of eligible in-flight runs" do
    described_class::IN_FLIGHT.each { |state| stub_status(state, []) }
    (1..6).each do |page|
      stub_page(page, Array.new(100) { |i| row((page - 1) * 100 + i) }, status: "queued", total: 601)
    end
    stub_page(7, [ row(601) ], status: "queued", total: 601)

    expect(client.in_flight_count).to eq(601)
  end

  [ "t1_1", "hackorum-slugs" ].each do |branch|
    it "refuses a truncated in-flight query containing #{branch} runs" do
      (1..10).each do |page|
        rows = Array.new(100) { |i| row((page - 1) * 100 + i, head_branch: branch) }
        stub_page(page, rows, status: "queued", total: 1001)
      end

      expect { client.in_flight_count }.to raise_error(described_class::Error, /truncated/)
    end
  end

  it "accepts a complete in-flight query exactly at the API limit" do
    described_class::IN_FLIGHT.each { |state| stub_status(state, []) }
    (1..10).each do |page|
      stub_page(page, Array.new(100) { |i| row((page - 1) * 100 + i) }, status: "queued", total: 1000)
    end

    expect(client.in_flight_count).to eq(1000)
  end

  [ "null", "[]", '{"workflow_runs":[null]}', "not json" ].each do |body|
    it "rejects malformed run data #{body}" do
      stub_request(:get, url).with(query: hash_including({})).to_return(status: 200, body: body)

      expect { client.in_flight_count }.to raise_error(described_class::Error)
    end
  end

  it "reserves reported slots when a short page is empty" do
    described_class::IN_FLIGHT.each { |state| stub_status(state, []) }
    stub_page(1, [], status: "in_progress", total: 7)

    expect(client.in_flight_count).to eq(7)
  end

  it "adds missing slots without counting excluded or ghost rows" do
    described_class::IN_FLIGHT.each { |state| stub_status(state, []) }
    rows = [ row(1), row(2, head_repository: nil), row(3, head_branch: "hackorum-slugs"),
             row(4, created_at: 60.days.ago.iso8601) ]
    stub_page(1, rows, status: "queued", total: 7)

    expect(client.in_flight_count).to eq(4)
  end

  it "keeps eligible rows at the end of ingestion despite a higher total" do
    stub_page(1, [ row(1), row(2, head_repository: nil) ], total: 7)

    expect(client.runs.map(&:id)).to eq([ 1 ])
  end

  it "does not subtract slots when the total is below the returned rows" do
    described_class::IN_FLIGHT.each { |state| stub_status(state, []) }
    stub_page(1, [ row(1), row(2) ], status: "queued", total: 1)

    expect(client.in_flight_count).to eq(2)
  end

  [ nil, -1, "unknown" ].each do |total|
    it "refuses an in-flight query with unusable total #{total.inspect}" do
      stub_page(1, [], status: "queued", total: total)

      expect { client.in_flight_count }.to raise_error(described_class::Error, /total_count/)
    end
  end

  [ :runs, :in_flight_count ].each do |method|
    it "does not return partial #{method} after a later page fails" do
      status = "queued" if method == :in_flight_count
      stub_page(1, Array.new(100) { |i| row(i) }, status: status, total: 101)
      stub_request(:get, url).with(query: hash_including("page" => "2"))
        .to_return(status: 503, body: "unavailable")

      expect { client.public_send(method) }.to raise_error(described_class::Error, /503/)
    end

    it "wraps network failures during #{method}" do
      stub_request(:get, url).with(query: hash_including({})).to_timeout

      expect { client.public_send(method) }.to raise_error(described_class::Error)
    end
  end
end
