require "rails_helper"
require "tmpdir"

# the processor's job, runner, verifier, uploads and client body against the server's result action and ingest
RSpec.describe "Triage processor to server", :webmock, type: :request do
  let(:headers) { { "Authorization" => "Bearer sekrit" } }
  let(:tmp) { Dir.mktmpdir("e2e") }
  let(:said) { [] }
  let(:targets) { %w[17/debug 17/release master/debug master/release] }
  let(:fix_sha) { "a1" * 20 }

  # the agent writes its test and the proof it ran; the mechanical steps write what pgt would
  let(:box_class) do
    Class.new do
      attr_reader :agent_runs, :mechanical_cmds, :root

      def initialize(answers, targets, fix_sha, root)
        @answers = answers
        @targets = targets
        @fix_sha = fix_sha
        @root = root
        @agent_runs = []
        @mechanical_cmds = []
      end

      def abort! = nil

      def run(mode:, cmd:, home:, name:, timeout:, out:, err:, proxy_dir:, job_dir: nil, env_file: nil)
        @agent_runs << cmd
        answer = @answers.shift or raise "unexpected agent turn"
        write_test(job_dir) if @agent_runs.size == 1
        events = [
          { event: "init", conversation_id: "8f9764d0-8b1c-48ae-a063-b50ad6f8e448" },
          { event: "step_update", step_update: { step_type: "agent_response", usage: { input_tokens: 10, output_tokens: 5 } } },
          { event: "result", result: { status: "SUCCESS", response: "", structured_output: answer,
                                       usage: { input_tokens: 100, output_tokens: 20, thinking_tokens: 3, cache_read_tokens: 50 } } }
        ]
        File.write(out, events.map(&:to_json).join("\n") + "\n")
        File.write(err, "some stderr\n")
        FileUtils.mkdir_p(proxy_dir)
        File.write(File.join(proxy_dir, "proxy.log"), "2026-12-01T00:00:00.000Z ALLOW daily-cloudcode-pa.googleapis.com:443\n")
        Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 12.0)
      end

      def mechanical(job_dir:, cmd:, name:, timeout:, out:, err:, env_file: nil)
        @mechanical_cmds << cmd[1]
        File.write(out, "")
        File.write(err, "")
        case cmd[1]
        when "pack" then File.write(File.join(job_dir, "test.patch"), "From 1 Mon Sep 17 00:00:00 2001\nSubject: [PATCH] Add test\n")
        when "matrix" then write_matrix(job_dir)
        when "points" then write_points(job_dir, cmd[cmd.index("--flavor") + 1])
        end
        Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 3.0)
      end

      private

      def write_test(job_dir)
        FileUtils.mkdir_p(File.join(job_dir, "test", "t"))
        manifest = { "kind" => "tap", "module" => "hackorum_t7", "tests" => [ "001_bug" ], "bug_checks" => [ "bug" ],
                     "expected" => @targets.to_h { |t| [ t, "pass" ] } }
        File.write(File.join(job_dir, "test", "test.json"), JSON.pretty_generate(manifest))
        File.write(File.join(job_dir, "test", "t", "001_bug.pl"), "ok(1, 'bug');\n")
        File.write(File.join(job_dir, "points.json"), JSON.dump("version" => "17", "flavor" => "release", "commit" => @fix_sha))
        FileUtils.mkdir_p(File.join(job_dir, "tmp"))
        File.write(File.join(job_dir, "tmp", "scratch.bin"), "x" * 1000)
      end

      def write_matrix(job_dir)
        FileUtils.mkdir_p(File.join(job_dir, "logs"))
        cells = @targets.to_h do |t|
          log = "logs/#{t.tr('/', '-')}.txt"
          File.write(File.join(job_dir, log), "==== attempt 1: pass ====\nok 1 - bug\n")
          [ t, { "outcome" => "pass", "signature" => nil, "duration_s" => 1.2, "sha" => "b" * 40, "log" => log,
                 "custom" => false, "reason" => nil } ]
        end
        File.write(File.join(job_dir, "matrix.json"), JSON.pretty_generate("module" => "hackorum_t7", "cells" => cells, "mismatches" => []))
      end

      def write_points(job_dir, flavor)
        body = { "version" => "17", "flavor" => flavor, "commit" => @fix_sha, "parent" => "c" * 40, "commit_outcome" => "pass",
                 "parent_outcome" => "fail", "signature" => { "checks" => [ "bug" ] }, "proven" => true }
        File.write(File.join(job_dir, "points.json"), JSON.pretty_generate(body))
        File.write(File.join(job_dir, "custom_builds.json"), JSON.dump([ { "n" => 1, "why" => "bisect", "role" => "bisect" } ]))
      end
    end
  end

  around do |ex|
    Dir.mktmpdir { |dir| with_env("LINEAGE_API_TOKEN" => "sekrit", "TRIAGE_BUNDLES_ROOT" => dir) { ex.run } }
  end

  before { Triage::Setup.call! }
  after { FileUtils.remove_entry(tmp) }

  def claim_and_download
    bug_thread
    post api_triage_claims_path, params: { worker: "box" }.to_json, headers: headers.merge("CONTENT_TYPE" => "application/json")
    claimed = JSON.parse(response.body)
    @run = TriageRun.find(claimed["run_id"])
    get bundle_api_triage_claim_path(@run), headers: headers
    expect(response).to have_http_status(:ok)
    tar = File.join(tmp, "dl.tar.gz")
    File.binwrite(tar, response.body)
    [ claimed, tar ]
  end

  def run_job(answers)
    claimed, tar = claim_and_download
    root = File.realpath(FileUtils.mkdir_p(File.join(tmp, "root")).first)
    token_dir = File.join(root, "agy-home", ".gemini", "antigravity-cli")
    FileUtils.mkdir_p(token_dir)
    File.write(File.join(token_dir, "antigravity-oauth-token"),
               JSON.dump("token" => { "access_token" => "ya29.#{'A' * 40}", "refresh_token" => "1//#{'R' * 40}" }, "id_token_email" => "x@y"))

    config = Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "agy")
    @paths = Triage::Processor::Paths.new(root:, topic_id: claimed["topic_id"], run_id: claimed["run_id"])
    claim = Lineage::Processor::Client::Claim.new(run_id: claimed["run_id"], topic_id: claimed["topic_id"], mode: claimed["mode"],
                                                  prompt_version: claimed["prompt_version"])
    @box = box_class.new(answers, targets, fix_sha, root)
    agy_home = Triage::Processor::AgyHome.new(root:)
    list = targets
    completer = lambda do |paths|
      installs = list.map { |t| { "target" => t, "version" => t.split("/").first, "sha" => "b" * 40, "state" => "ok" } }
      [ paths.env_file, paths.verify_env_file ].each { |f| File.write(f, JSON.dump("installs" => installs, "limits" => {})) }
    end
    @job = Triage::Processor::Job.new(
      paths: @paths, claim:, config:, runner: Triage::AgyRunner.new(config:, agy_box: @box, agy_home:), completer:,
      verifier: Triage::Processor::Verifier.new(config:, agy_box: @box), uploads: Triage::Processor::Uploads.new(config:),
      home: agy_home, quota: nil, stop: Lineage::Processor::StopFlag.new, say: ->(l) { said << l }
    )
    @job.run(tar)
  end

  # the body the processor's client sends, posted to the server's result action
  def deliver(report)
    client = Triage::Processor::Client.new(server: "http://proc.test", token: "sekrit")
    captured = nil
    stub_request(:post, "http://proc.test/api/triage/claims/#{@run.id}/result").with { |req| captured = req }
                                                                               .to_return(status: 200, body: "{}")
    client.submit_result(@run.id, report.fields, result_path: report.result_path, files: report.files || {})
    post result_api_triage_claim_path(@run), params: captured.body, headers: headers.merge("CONTENT_TYPE" => captured.headers["Content-Type"])
    JSON.parse(response.body)
  end

  def already_fixed(extra = {})
    triage_result({ "verdict" => "already_fixed", "impact" => nil, "affected_versions" => [],
                    "fix" => { "status" => "found", "commits" => [ { "sha" => fix_sha, "version" => "17" } ], "evidence" => "diff" } }
                    .merge(extra))
  end

  it "ends a run with an own test, a proven fix and a matrix as done, with the mechanical facts stored" do
    report = run_job([ already_fixed ])

    expect(report.kind).to eq(:upload)
    expect(report.fields[:failure_kind]).to be_nil
    expect(@box.agent_runs.first).to include("--mode", "accept-edits", "--settings", "--add-dir")
    expect(@box.agent_runs.first[2]).to start_with("Your working directory is #{@paths.job_dir}.")
    expect(@box.mechanical_cmds).to eq(%w[pack matrix points])
    reply = deliver(report)
    expect(reply["status"]).to eq("done")

    @run.reload
    expect(@run).to have_attributes(status: "done", verdict: "already_fixed", has_test: true, input_tokens: 100,
                                    output_tokens: 23)
    expect(@run.files.pluck(:name)).to include("test.json", "test.patch", "matrix.json", "points.json", "custom_builds.json",
                                               "logs/17-debug.txt", "logs/agent-events.txt", "logs/agent-stderr.txt",
                                               "logs/proxy.txt")
    expect(@run.checks.where(at_commit: false).pluck(:version, :flavor, :outcome))
      .to match_array(targets.map { |t| [ *t.split("/"), "pass" ] })
    expect(@run.checks.where(at_commit: true).pluck(:sha, :outcome)).to match_array([ [ "c" * 40, "fail" ], [ fix_sha, "pass" ] ])
    expect(@run.commits.sole).to have_attributes(role: "fix", sha: fix_sha, found_by: "bisect")
    expect(@run.files.find_by(name: "points.json").body).to include("\"flavor\": \"release\"")

    @job.uploaded!(reply["status"])
    expect([ @paths.job_dir, @paths.ctl_dir ].map { |d| File.exist?(d) }).to eq([ false, false ])
  end

  it "gives a result that breaks a server rule the correction turn, and the corrected one ends done" do
    report = run_job([ already_fixed("impact" => triage_result["impact"]), already_fixed ])

    expect(@box.agent_runs.size).to eq(2)
    expect(@box.agent_runs[1][2]).to include(Triage::Processor::Job::RULES_HEAD, "impact needed exactly with confirmed_bug")
    expect(@box.mechanical_cmds).to eq(%w[pack matrix points])
    expect(report.fields[:failure_kind]).to be_nil
    expect(deliver(report)["status"]).to eq("done")
    expect(@run.reload).to have_attributes(status: "done", verdict: "already_fixed", impact: nil)
  end
end
