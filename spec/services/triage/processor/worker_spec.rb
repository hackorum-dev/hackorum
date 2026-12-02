require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Worker do
  let(:tmp) { Dir.mktmpdir("worker") }
  let(:root) { File.join(tmp, "root") }
  let(:overrides) { {} }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, overrides) }
  let(:stop) { Lineage::Processor::StopFlag.new }
  let(:said) { [] }
  let(:events) { [] }
  let(:slept) { [] }
  let(:adopted) { [] }
  let(:claim) { claim_for(42) }
  let(:steps) { [] }
  let(:jobs) { [] }

  let(:client) do
    Class.new do
      attr_accessor :claims, :reply, :submit_error, :download, :on_heartbeat, :on_submit, :on_release
      attr_reader :submitted, :released, :downloads, :heartbeats, :claimed

      def initialize(events)
        @events = events
        @claims = []
        @claimed = 0
        @submitted = []
        @released = []
        @downloads = []
        @heartbeats = 0
        @reply = { "status" => "done", "error" => nil }
      end

      def claim(worker:, phases:)
        @events << :claim
        @claimed += 1
        found = @claims.shift
        found.respond_to?(:call) ? found.call : found
      end

      def download_bundle(run_id, to:)
        @downloads << [ run_id, to ]
        return @download.call(to) if @download

        File.write(to, "tarball")
        to
      end

      def heartbeat(run_id)
        @heartbeats += 1
        @on_heartbeat&.call(run_id)
        true
      end

      def submit_result(run_id, fields, result_path:, files:)
        @events << :submit
        @submitted << { run_id:, fields:, result_path:, files: }
        @on_submit&.call
        raise @submit_error if @submit_error

        @reply.respond_to?(:call) ? @reply.call(fields) : @reply
      end

      def release(run_id)
        @events << :release
        @released << run_id
        @on_release&.call
      end
    end.new(events)
  end

  let(:quota) do
    Class.new do
      attr_accessor :verdicts, :missing_ids, :errors, :on_read
      attr_reader :reads

      def initialize(events)
        @events = events
        @verdicts = []
        @missing_ids = []
        @errors = []
        @reads = 0
      end

      def read
        @events << :quota
        @reads += 1
        @on_read&.call
        error = @errors.shift
        raise error if error

        { "3p-5h" => :bucket }
      end

      def missing(_buckets) = @missing_ids
      def decide(_buckets) = @verdicts.shift || [ :go ]
    end.new(events)
  end

  let(:runner) do
    Class.new do
      attr_reader :aborts
      attr_accessor :name

      def initialize
        @aborts = 0
        @name = "agy"
      end

      def abort! = @aborts += 1
      def aborted? = @aborts > 0
    end.new
  end

  let(:lock) do
    Class.new do
      attr_accessor :parked_dirs, :busy
      attr_reader :roots

      def initialize(events)
        @events = events
        @parked_dirs = []
        @roots = []
      end

      def hold(root)
        raise Triage::Box::Lock::Busy, "another triage job holds #{root}/lock" if @busy

        @roots << root
        @events << :hold
        begin
          yield
        ensure
          @events << :unhold
        end
      end

      def parked(root)
        @roots << root
        @parked_dirs
      end
    end.new(events)
  end

  let(:job_class) do
    Class.new do
      attr_reader :paths, :claim, :calls

      def initialize(paths, claim, events, step)
        @paths = paths
        @claim = claim
        @events = events
        @step = step
        @calls = []
      end

      def run(tar)
        @calls << [ :run, tar ]
        perform
      end

      def resume
        @calls << [ :resume ]
        perform
      end

      def uploaded!(status)
        @calls << [ :uploaded!, status ]
      end

      def park_upload!(reason)
        @calls << [ :park_upload!, reason ]
      end

      private

      def perform
        @events << :job
        raise "unexpected job" unless @step

        @step.respond_to?(:call) ? @step.call(self) : @step
      end
    end
  end

  let(:factory) do
    ->(paths:, claim:) { job_class.new(paths, claim, events, steps.shift).tap { |job| jobs << job } }
  end

  let(:adopt) do
    lambda do |paths, run_id|
      adopted << [ paths.run_id, run_id ]
      paths
    end
  end

  after { FileUtils.rm_rf(tmp) }

  def claim_for(run_id, topic_id: 7, prompt_version: "p1")
    Lineage::Processor::Client::Claim.new(run_id:, topic_id:, mode: "first", prompt_version:)
  end

  def worker(**opts)
    described_class.new(client:, config:, root:, runner:, quota:, worker_name: "w", stop:, job_factory: factory,
                        say: ->(line) { said << line }, lock:, sleeper: ->(s) { slept << s }, adopt:, heartbeat_s: 60,
                        free_space: ->(_) { (@free || 100.0).then { |f| f.respond_to?(:call) ? f.call : f } },
                        server_sleeps: [ 0, 0 ], release_sleeps: [ 0 ], bundle_poll: 0, **opts)
  end

  def report(kind = :upload, failure_kind: nil, reason: nil)
    return Triage::Processor::Job::Report.new(kind:, reason:) unless kind == :upload

    fields = { exit_code: failure_kind ? 1 : 0, failure_kind:, duration_s: 12.5 }.compact
    Triage::Processor::Job::Report.new(kind:, fields:, result_path: File.join(tmp, "result.json"),
                                       files: { "test.patch" => File.join(tmp, "test.patch") })
  end

  def paths_for(run_id, topic_id: 7)
    Triage::Processor::Paths.new(root:, topic_id:, run_id:)
  end

  def park(run_id, topic_id: 7, prompt_version: "p1", state: nil, stage: "agent", age: 0)
    paths = paths_for(run_id, topic_id:).create!
    File.write(File.join(paths.job_dir, "work.txt"), "kept")
    File.write(paths.state, state || JSON.dump(topic_id:, run_id:, server_run_id: run_id, prompt_version:, stage:))
    FileUtils.touch(paths.parked)
    File.utime(Time.now - age, Time.now - age, paths.parked)
    lock.parked_dirs << paths.job_dir
    paths
  end

  def gone?(paths) = !File.exist?(paths.job_dir) && !File.exist?(paths.ctl_dir)

  def run_job(steps_list = [ report ], claims: [ claim ], **opts)
    client.claims = claims
    steps.concat(steps_list)
    worker(**opts).run_one
  end

  describe "quota gate" do
    it "claims and runs when the quota says go" do
      out = run_job
      expect(out).to have_attributes(kind: :done, claim:, status: "done")
      expect(jobs.first.calls.first).to eq([ :run, File.join(paths_for(42).ctl_dir, "download.tar.gz") ])
      expect(stop.set?).to be(false)
    end

    it "stops on a quota stop without claiming" do
      quota.verdicts = [ [ :stop, "weekly limit: 1% left" ] ]
      out = run_job
      expect(out.kind).to eq(:stopped)
      expect(out.error).to include("weekly limit")
      expect(stop.set?).to be(true)
      expect(client.claimed).to eq(0)
      expect(said).to include(a_string_including("weekly limit"))
    end

    it "waits out a quota wait in slices, reads again, then claims" do
      quota.verdicts = [ [ :wait, Time.now.utc + 65, "5-hour limit: 3% left" ], [ :go ] ]
      out = run_job
      expect(out.kind).to eq(:done)
      expect(quota.reads).to eq(2)
      expect(slept).to all(be <= 30)
      expect(slept.sum).to be_within(1).of(65)
      expect(said).to include(a_string_including("5-hour limit", "waiting until"))
      expect(events.first(4)).to eq([ :hold, :quota, :quota, :claim ])
    end

    it "ends a quota wait when the stop flag is set" do
      quota.verdicts = [ [ :wait, Time.now.utc + 3600, "5-hour limit" ] ]
      out = run_job(sleeper: ->(_) { stop.set! })
      expect(out.kind).to eq(:stopped)
      expect(quota.reads).to eq(1)
      expect(client.claimed).to eq(0)
    end

    context "with on_limit stop" do
      let(:overrides) { { on_limit: "stop" } }

      it "stops at a quota wait" do
        quota.verdicts = [ [ :wait, Time.now.utc + 3600, "5-hour limit: 3% left" ] ]
        out = run_job
        expect(out.kind).to eq(:stopped)
        expect(out.error).to include("5-hour limit")
        expect(stop.set?).to be(true)
        expect(slept).to be_empty
        expect(client.claimed).to eq(0)
      end
    end

    it "goes on when the quota check fails" do
      quota.errors = [ Triage::Processor::Quota::Error.new("quota check timed out") ]
      expect(run_job.kind).to eq(:done)
      expect(said).to include(a_string_including("quota check timed out"))
      expect(stop.set?).to be(false)
    end

    it "stops without a login" do
      quota.errors = [ Triage::Processor::AgyHome::NoLogin.new("agy login token is missing, run: task triage-login") ]
      out = run_job
      expect(out.kind).to eq(:stopped)
      expect(stop.set?).to be(true)
      expect(client.claimed).to eq(0)
      expect(said).to include(a_string_including("task triage-login"))
    end

    it "stops on any runner's missing login" do
      quota.errors = [ Triage::Processor::NoLogin.new("login missing, run: task triage-login") ]
      expect(run_job).to have_attributes(kind: :stopped, error: "login missing, run: task triage-login")
      expect(client.claimed).to eq(0)
    end

    [ nil, Triage::Processor::Quota::Error.new("quota check aborted") ].each do |error|
      it "claims nothing when the flag is set during the quota read#{' that fails' if error}" do
        quota.on_read = -> { stop.set! }
        quota.errors = [ error ].compact
        out = run_job
        expect(out.kind).to eq(:stopped)
        expect(client.claimed).to eq(0)
        expect(client.released).to be_empty
      end
    end

    it "says once that missing buckets are not gated" do
      quota.missing_ids = [ "3p-weekly" ]
      client.claims = [ claim, claim_for(43) ]
      steps.concat([ report, report ])
      w = worker
      2.times { expect(w.run_one.kind).to eq(:done) }
      expect(said.grep(/3p-weekly/).size).to eq(1)
    end
  end

  describe "claim" do
    it "returns empty without a claim" do
      expect(run_job(claims: [ nil ]).kind).to eq(:empty)
      expect(jobs).to be_empty
      expect(stop.set?).to be(false)
    end

    it "stops once the claim retries run out" do
      out = run_job(claims: Array.new(3) { -> { raise Lineage::Processor::Client::Error, "ECONNREFUSED" } })
      expect(out.kind).to eq(:stopped)
      expect(client.claimed).to eq(3)
      expect(stop.set?).to be(true)
      expect(client.released).to be_empty
    end

    it "does nothing once the stop flag is set" do
      stop.set!
      expect(run_job.kind).to eq(:stopped)
      expect(events).to be_empty
    end

    it "releases a claim made while the flag was set and leaves parked jobs alone" do
      other = park(40, topic_id: 8)
      out = run_job(claims: [ -> { stop.set!; claim } ])
      expect(out).to have_attributes(kind: :stopped, claim:)
      expect(client.released).to eq([ 42 ])
      expect(File.file?(other.parked)).to be(true)
      expect(File.exist?(paths_for(42).job_dir)).to be(false)
      expect(client.downloads).to be_empty
      expect(jobs).to be_empty
    end

    it "says once that parked jobs stay on disk when the queue is empty" do
      park(40)
      client.claims = [ nil, nil ]
      w = worker
      2.times { expect(w.run_one.kind).to eq(:empty) }
      expect(said.grep(/parked/)).to eq([ "queue is empty; 1 parked job(s) stay on disk and block triage-refresh: " \
                                           "--drop-parked removes them" ])
    end

    it "does not count the parked jobs of its peers" do
      crew = Triage::Processor::Crew.new(drain: stop)
      crew.use(park(40).job_dir)
      client.claims = [ nil ]
      expect(worker(crew:).run_one.kind).to eq(:empty)
      expect(said.grep(/parked/)).to be_empty
    end

    it "says nothing about parked jobs when there are none" do
      expect(run_job(claims: [ nil ]).kind).to eq(:empty)
      expect(said).to be_empty
    end
  end

  describe "upload" do
    it "uploads the report and tells the job the server's status" do
      client.reply = { "status" => "failed", "error" => "schema: x" }
      out = run_job
      expect(client.submitted).to eq([ { run_id: 42, fields: { exit_code: 0, duration_s: 12.5 },
                                         result_path: File.join(tmp, "result.json"),
                                         files: { "test.patch" => File.join(tmp, "test.patch") } } ])
      expect(jobs.first.calls).to eq([ [ :run, File.join(paths_for(42).ctl_dir, "download.tar.gz") ], [ :uploaded!, "failed" ] ])
      expect(out).to have_attributes(kind: :done, status: "failed", duration_s: 12.5)
      expect(client.released).to be_empty
    end

    it "refuses when the server rejects the upload, and the job cleans up" do
      client.submit_error = Lineage::Processor::Client::Conflict.new("409: not claimed")
      out = run_job
      expect(out).to have_attributes(kind: :refused, error: "409: not claimed")
      expect(said).to include(a_string_including("already has a result for run 42 or dropped the claim"))
      expect(jobs.first.calls.last).to eq([ :uploaded!, "refused" ])
      expect(stop.set?).to be(false)
      expect(client.released).to be_empty
    end

    it "parks the upload, releases and stops when the upload retries run out" do
      client.submit_error = Lineage::Processor::Client::Error.new("502")
      out = run_job
      expect(out.kind).to eq(:stopped)
      expect(client.submitted.size).to eq(3)
      expect(jobs.first.calls.last).to eq([ :park_upload!, "502" ])
      expect(client.released).to eq([ 42 ])
      expect(stop.set?).to be(true)
      expect(said).to include("upload of run 42 failed (502): the result is kept and goes out with the next claim of " \
                              "topic 7 (the claim was released)")
    end

    it "does not cut the upload retries short on a stop" do
      calls = 0
      client.on_submit = -> { calls += 1; stop.set!; raise Lineage::Processor::Client::Error, "502" if calls == 1 }
      out = run_job
      expect(out).to have_attributes(kind: :done, status: "done")
      expect(client.submitted.size).to eq(2)
      expect(client.released).to be_empty
      expect(jobs.first.calls.last).to eq([ :uploaded!, "done" ])
    end

    describe "refusals" do
      def refusing(results)
        client.claims = results.each_index.map { |i| claim_for(60 + i) }
        steps.concat(results.map { report })
        client.on_submit = -> { raise Lineage::Processor::Client::Conflict, "409: not claimed" if results.shift == :refused }
        w = worker
        client.claims.size.times.map { w.run_one }
      end

      it "stops after three refused runs in a row" do
        outs = refusing(%i[refused refused refused])
        expect(outs.map(&:kind)).to eq(%i[refused refused stopped])
        expect(outs.last.error).to eq("409: not claimed")
        expect(stop.set?).to be(true)
        expect(said).to include("3 runs refused in a row, stopping")
      end

      it "starts the count again after a run that was taken" do
        outs = refusing(%i[refused refused done refused refused])
        expect(outs.map(&:kind)).to eq(%i[refused refused done refused refused])
        expect(stop.set?).to be(false)
      end
    end
  end

  describe "failure counting" do
    def failing(kinds, reply: nil)
      client.reply = reply || ->(fields) { { "status" => fields[:failure_kind] ? "failed" : "done" } }
      client.claims = kinds.each_index.map { |i| claim_for(50 + i) }
      steps.concat(kinds.map { |kind| report(failure_kind: kind) })
      w = worker
      kinds.map { w.run_one }
    end

    %w[processor agent schema].each do |kind|
      it "stops after three #{kind} failures in a row" do
        outs = failing([ kind ] * 3)
        expect(outs.map(&:kind)).to eq(%i[done done stopped])
        expect(outs.last.status).to eq("failed")
        expect(stop.set?).to be(true)
        expect(said).to include(a_string_including("3 #{kind} failures in a row"))
        expect(client.released).to be_empty
      end
    end

    it "counts a server-side ingest failure" do
      outs = failing([ nil ] * 3, reply: { "status" => "failed", "failure_kind" => "ingest", "error" => "boom" })
      expect(outs.map(&:kind)).to eq(%i[done done stopped])
      expect(said).to include(a_string_including("3 ingest failures in a row"))
    end

    %w[verify leak timeout].each do |kind|
      it "does not count #{kind} failures" do
        status = kind == "timeout" ? "timeout" : "failed"
        outs = failing([ kind ] * 4, reply: ->(fields) { { "status" => status, "failure_kind" => fields[:failure_kind] } })
        expect(outs.map(&:kind)).to all(eq(:done))
        expect(stop.set?).to be(false)
      end
    end

    it "resets the count on a success" do
      outs = failing([ "processor", "processor", nil, "processor", "processor" ])
      expect(outs.map(&:kind)).to all(eq(:done))
      expect(stop.set?).to be(false)
    end

    it "stops after five failed runs in a row of any kind" do
      outs = failing(%w[verify leak verify timeout verify])
      expect(outs.map(&:kind)).to eq(%i[done done done done stopped])
      expect(outs.last.status).to eq("failed")
      expect(stop.set?).to be(true)
      expect(said).to include("5 failed runs in a row, stopping: look at them before going on")
    end

    context "with refused runs" do
      let(:echo) { ->(fields) { { "status" => fields[:failure_kind] ? "failed" : "done", "failure_kind" => fields[:failure_kind] } } }

      it "goes on through any number of refused runs in a row" do
        outs = failing([ "refused" ] * 6, reply: echo)
        expect(outs.map(&:kind)).to all(eq(:done))
        expect(stop.set?).to be(false)
      end

      it "neither counts nor resets a run of agent failures" do
        outs = failing(%w[agent agent refused agent], reply: echo)
        expect(outs.map(&:kind)).to eq(%i[done done done stopped])
        expect(said).to include(a_string_including("3 agent failures in a row"))
      end

      it "neither counts nor resets a run of failed runs" do
        outs = failing(%w[verify verify verify verify refused verify], reply: echo)
        expect(outs.map(&:kind)).to eq(%i[done done done done done stopped])
        expect(said).to include("5 failed runs in a row, stopping: look at them before going on")
      end
    end

    it "does not stop after four failed runs and a success" do
      outs = failing([ "verify", "verify", "verify", "verify", nil, "verify", "verify" ])
      expect(outs.map(&:kind)).to all(eq(:done))
      expect(stop.set?).to be(false)
    end
  end

  describe "parked and stopped reports" do
    { parked: "usage limit hit 12 times", stopped: "auth: login rejected" }.each do |kind, reason|
      it "releases the claim, sets the flag and keeps the job dir on #{kind}" do
        out = run_job([ report(kind, reason:) ])
        expect(out).to have_attributes(kind: :stopped, status: kind.to_s, error: reason)
        expect(client.released).to eq([ 42 ])
        expect(client.submitted).to be_empty
        expect(stop.set?).to be(true)
        expect(File.directory?(paths_for(42).job_dir)).to be(true)
        expect(said).to include(a_string_including(reason))
      end
    end
  end

  describe "parked jobs" do
    it "takes over a parked job of the claimed thread in its directories, talking to the server as the new run" do
      old = park(40)
      out = run_job
      expect(out.kind).to eq(:done)
      expect(adopted).to eq([ [ "40", 42 ] ])
      expect(File.read(File.join(old.job_dir, "work.txt"))).to eq("kept")
      expect(Dir.exist?(paths_for(42).job_dir)).to be(false)
      expect(jobs.first.calls).to eq([ [ :resume ], [ :uploaded!, "done" ] ])
      expect(jobs.first.paths.run_id).to eq("40")
      expect(jobs.first.claim.run_id).to eq(42)
      expect(client.downloads).to be_empty
      expect(client.submitted.map { |s| s[:run_id] }).to eq([ 42 ])
    end

    it "removes a parked job of the claimed thread with another prompt version at once" do
      other_version = park(40, prompt_version: "p0")
      out = run_job
      expect(out.kind).to eq(:done)
      expect(gone?(other_version)).to be(true)
      expect(adopted).to be_empty
      expect(client.downloads.size).to eq(1)
      expect(jobs.first.calls.first.first).to eq(:run)
    end

    it "removes a parked job of another thread once its marker is older than parked_keep_s" do
      other_thread = park(41, topic_id: 8, age: config.parked_keep_s + 60)
      expect(run_job.kind).to eq(:done)
      expect(gone?(other_thread)).to be(true)
      expect(said).to include("removing parked run 41 of topic 8")
    end

    it "leaves a younger parked job of another thread and says so once" do
      other_thread = park(41, topic_id: 8, age: config.parked_keep_s - 60)
      client.claims = [ claim, claim_for(43) ]
      steps.concat([ report, report ])
      w = worker
      2.times { expect(w.run_one.kind).to eq(:done) }
      expect(File.file?(other_thread.parked)).to be(true)
      expect(File.read(File.join(other_thread.job_dir, "work.txt"))).to eq("kept")
      expect(said.grep(/waits/)).to eq([ "a parked job of thread 8 waits for its thread" ])
      expect(adopted).to be_empty
    end

    it "removes a parked job with an unreadable state" do
      broken = park(40, state: "{not json")
      expect(run_job.kind).to eq(:done)
      expect(gone?(broken)).to be(true)
      expect(adopted).to be_empty
      expect(jobs.first.calls.first.first).to eq(:run)
    end

    it "takes over one of two parked jobs of the claimed thread and removes the other" do
      first = park(40)
      second = park(41)
      expect(run_job.kind).to eq(:done)
      expect(adopted).to eq([ [ "40", 42 ] ])
      expect(jobs.first.paths.job_dir).to eq(first.job_dir)
      expect(gone?(second)).to be(true)
      expect(jobs.first.calls.first).to eq([ :resume ])
    end

    it "says and leaves a parked dir that is not a job dir" do
      odd = File.join(tmp, "elsewhere", "7", "40")
      FileUtils.mkdir_p(odd)
      lock.parked_dirs << odd
      expect(run_job.kind).to eq(:done)
      expect(File.directory?(odd)).to be(true)
      expect(said).to include(a_string_including(odd))
    end

    it "stops and releases when the take-over fails" do
      park(40)
      out = run_job(adopt: ->(_, _) { raise ArgumentError, "run 42 already exists" })
      expect(out.kind).to eq(:stopped)
      expect(out.error).to include("already exists")
      expect(client.released).to eq([ 42 ])
      expect(stop.set?).to be(true)
      expect(jobs).to be_empty
    end
  end

  describe "bundle" do
    it "stops on the first refused bundle" do
      client.download = ->(_) { raise Lineage::Processor::Client::Conflict, "409: bundle failed: kaput" }
      out = run_job
      expect(out.kind).to eq(:stopped)
      expect(out.error).to include("kaput")
      expect(stop.set?).to be(true)
      expect(jobs).to be_empty
    end

    it "releases the claim and removes the run when stopped while the bundle builds" do
      client.download = ->(_) { stop.set!; nil }
      out = run_job
      expect(out).to have_attributes(kind: :stopped, status: "aborted")
      expect(client.released).to eq([ 42 ])
      expect(gone?(paths_for(42))).to be(true)
      expect(jobs).to be_empty
    end

    it "releases the claim and removes the run when the flag is set during a failing download" do
      client.download = ->(_) { stop.set!; raise Lineage::Processor::Client::Error, "boom" }
      out = run_job
      expect(out).to have_attributes(kind: :stopped, status: "aborted")
      expect(client.released).to eq([ 42 ])
      expect(gone?(paths_for(42))).to be(true)
      expect(jobs).to be_empty
    end

    it "releases the claim and removes the run when the flag is set during the download" do
      client.download = ->(to) { File.write(to, "tarball"); stop.set!; to }
      out = run_job
      expect(out).to have_attributes(kind: :stopped, status: "aborted")
      expect(client.downloads.size).to eq(1)
      expect(client.released).to eq([ 42 ])
      expect(gone?(paths_for(42))).to be(true)
      expect(jobs).to be_empty
    end
  end

  describe "heartbeat" do
    it "beats while the job runs and not after" do
      out = run_job([ ->(_) { sleep 0.15; report } ], heartbeat_s: 0.01)
      expect(out.kind).to eq(:done)
      beats = client.heartbeats
      expect(beats).to be >= 1
      sleep 0.05
      expect(client.heartbeats).to eq(beats)
    end

    it "leaves no thread behind" do
      before = Thread.list
      run_job([ ->(_) { sleep 0.05; report } ], heartbeat_s: 0.01)
      expect(Thread.list - before).to be_empty
    end

    def until_aborted
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      sleep 0.01 until runner.aborted? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end

    it "aborts the runner and refuses when the claim is lost, and the job cleans up its report" do
      started = false
      swept = nil
      client.on_heartbeat = lambda do |_|
        next unless started

        swept = client.heartbeats
        raise Lineage::Processor::Client::Conflict, "409: claim swept"
      end
      out = run_job([ ->(_) { started = true; until_aborted; report } ], heartbeat_s: 0.01)
      expect(out).to have_attributes(kind: :refused, error: "run 42 is no longer claimed")
      expect(jobs.first.calls.last).to eq([ :uploaded!, "refused" ])
      expect(runner.aborts).to eq(1)
      expect(client.heartbeats).to eq(swept)
      expect(client.submitted).to be_empty
      expect(client.released).to be_empty
      expect(stop.set?).to be(false)
      expect(said).to include(a_string_including("no longer claimed"))
    end

    it "does not start the job when the claim is lost during the download" do
      client.on_heartbeat = ->(_) { raise Lineage::Processor::Client::Conflict, "409: claim swept" }
      client.download = ->(to) { until_aborted; File.write(to, "tarball"); to }
      out = run_job(heartbeat_s: 0.01)
      expect(out).to have_attributes(kind: :refused, error: "run 42 is no longer claimed")
      expect(jobs).to be_empty
      expect(client.submitted).to be_empty
      expect(client.released).to be_empty
    end

    it "stops beating before the upload" do
      during = nil
      client.on_heartbeat = ->(_) { raise Lineage::Processor::Client::Conflict, "409: result taken" if during }
      client.on_submit = -> { during = client.heartbeats; sleep 0.05 }
      out = run_job([ ->(_) { sleep 0.05; report } ], heartbeat_s: 0.01)
      expect(out.kind).to eq(:done)
      expect(during).to be >= 1
      expect(client.heartbeats).to eq(during)
      expect(runner.aborts).to eq(0)
      expect(said.grep(/lost its claim/)).to be_empty
    end

    it "stops beating before a release" do
      at_release = nil
      client.on_release = -> { at_release = client.heartbeats; sleep 0.05 }
      out = run_job([ ->(_) { sleep 0.05; report(:parked, reason: "usage limit") } ], heartbeat_s: 0.01)
      expect(out.kind).to eq(:stopped)
      expect(at_release).to be >= 1
      expect(client.heartbeats).to eq(at_release)
    end

    it "says a heartbeat error and goes on" do
      calls = 0
      client.on_heartbeat = ->(_) { calls += 1; raise Lineage::Processor::Client::Error, "502" if calls == 1 }
      out = run_job([ ->(_) { sleep 0.15; report } ], heartbeat_s: 0.01)
      expect(out.kind).to eq(:done)
      expect(client.heartbeats).to be >= 2
      expect(runner.aborts).to eq(0)
      expect(said).to include(a_string_including("heartbeat of run 42 failed: 502"))
    end
  end

  describe "free space" do
    it "stops before a claim when less than min_free_gb is free" do
      @free = 12.7
      out = run_job
      expect(out).to have_attributes(kind: :stopped, error: "only 12 GB free")
      expect(said).to include("only 12 GB free under #{root}, stopping")
      expect(stop.set?).to be(true)
      expect(client.claimed).to eq(0)
    end

    it "says a df that can not be read and claims" do
      @free = -> { raise Triage::Processor::FreeSpace::Error, "df failed: no such file" }
      expect(run_job.kind).to eq(:done)
      expect(said).to include("free space under #{root} not known, going on: df failed: no such file")
    end

    it "asks the size of the root" do
      asked = []
      out = run_job(free_space: ->(path) { asked << path; 20.0 })
      expect(out.kind).to eq(:done)
      expect(asked).to eq([ root ])
    end
  end

  describe "sandbox preflight" do
    let(:wanted) { Triage::Processor::SandboxCheck::WANTED }

    def checked(facts) = Triage::Processor::SandboxCheck::Result.new(facts:, answer: "", denied: 1, stderr: "")

    it "runs once per process, after the quota gate, before the first claim" do
      client.claims = [ claim, claim_for(43) ]
      steps.concat([ report, report ])
      w = worker(sandbox_check: -> { events << :sandbox; checked(wanted.dup) })
      2.times { expect(w.run_one.kind).to eq(:done) }
      expect(events.count(:sandbox)).to eq(1)
      expect(events.first(4)).to eq(%i[hold quota sandbox claim])
      expect(said).to include("agy's sandbox holds: #{wanted.map { |k, v| "#{k}=#{v}" }.join(" ")}")
    end

    it "stops before a claim when the sandbox does not hold" do
      out = run_job(sandbox_check: -> { checked(wanted.merge("bypass" => "allowed").except("pgt")) })
      expect(out).to have_attributes(kind: :stopped, error: "sandbox check failed: pgt=missing bypass=allowed")
      expect(said).to include("agy's sandbox does not hold: pgt=missing bypass=allowed; run task triage-sandboxtest")
      expect(stop.set?).to be(true)
      expect(client.claimed).to eq(0)
    end

    it "puts the error of a check that could not run in the halt" do
      result = Triage::Processor::SandboxCheck::Result.new(facts: {}, answer: "", denied: 0, stderr: "", error: "usage limit")
      out = run_job(sandbox_check: -> { result })
      expect(out.kind).to eq(:stopped)
      expect(said.last).to include("; usage limit; run task triage-sandboxtest")
    end

    it "names the runner whose sandbox it checked" do
      runner.name = "codex"
      codex = Triage::Processor::CodexSandboxCheck::WANTED
      checked = ->(facts) { Triage::Processor::CodexSandboxCheck::Result.new(facts:, answer: "", denied: 0, stderr: "") }
      expect(run_job(sandbox_check: -> { checked.(codex.dup) }).kind).to eq(:done)
      expect(said).to include("codex's sandbox holds: #{codex.map { |k, v| "#{k}=#{v}" }.join(" ")}")

      out = run_job(sandbox_check: -> { checked.(codex.merge("token" => "visible")) })
      expect(out.error).to eq("sandbox check failed: token=visible")
      expect(said.last).to eq("codex's sandbox does not hold: token=visible; run task triage-sandboxtest")
    end

    it "carries the reason of a check that could not run" do
      error = Triage::Processor::SandboxCheck::Result.new(facts: { "check" => "error" }, answer: "", denied: 0, stderr: "",
                                                          error: "Errno::ENOENT: No such file or directory - podman")
      expect(run_job(sandbox_check: -> { error }).kind).to eq(:stopped)
      expect(said.last).to end_with("Errno::ENOENT: No such file or directory - podman; run task triage-sandboxtest")
    end

    it "stops on a missing login of the check" do
      out = run_job(sandbox_check: -> { raise Triage::Processor::NoLogin, "login missing, run: task triage-login" })
      expect(out).to have_attributes(kind: :stopped, error: "login missing, run: task triage-login")
      expect(client.claimed).to eq(0)
    end

    it "does not check while the quota gate stops" do
      quota.verdicts = [ [ :stop, "weekly limit: 1% left" ] ]
      ran = false
      expect(run_job(sandbox_check: -> { ran = true; checked(wanted.dup) }).kind).to eq(:stopped)
      expect(ran).to be(false)
    end
  end

  describe "a parked upload, with the real job" do
    let(:factory) do
      home = Struct.new(:secret) { def secrets(_ = nil) = [ secret ] }.new("ya29.#{'s' * 30}")
      runner = Struct.new(:model, :effort).new("m", "high")
      lambda do |paths:, claim:|
        Triage::Processor::Job.new(paths:, claim:, config:, runner:, completer: nil, verifier: nil, uploads: nil, home:,
                                   quota: nil, stop:, say: ->(line) { said << line })
      end
    end
    let(:adopt) { ->(paths, run_id) { Triage::Processor::Job.adopt!(paths, run_id:) } }

    def park_upload(run_id, files:)
      paths = park(run_id, stage: "upload")
      File.write(paths.result, JSON.dump(triage_result))
      files = files.to_h { |name, body| [ name, File.join(paths.ctl_dir, name.tr("/", "_")).tap { |f| File.write(f, body) } ] }
      fields = { exit_code: 0, timed_out: false, duration_s: 99.5, model: "m", effort: "high" }
      File.write(paths.report, JSON.dump(kind: "upload", fields:, result_path: paths.result, files:))
      [ paths, fields, files ]
    end

    it "uploads the saved report under the new claim and then removes the job" do
      paths, fields, files = park_upload(40, files: { "test.patch" => "diff", "logs/agent-stderr.txt" => "err" })
      out = run_job([], claims: [ claim ])
      expect(out).to have_attributes(kind: :done, status: "done")
      expect(client.submitted).to eq([ { run_id: 42, fields:, result_path: paths.result, files: } ])
      expect(client.downloads).to be_empty
      expect(gone?(paths)).to be(true)
    end

    it "uploads a processor failure when a file of the saved report is gone" do
      paths, _, files = park_upload(40, files: { "test.patch" => "diff" })
      File.delete(files["test.patch"])
      run_job([], claims: [ claim ])
      sent = client.submitted.sole
      expect(sent).to include(run_id: 42, result_path: nil, files: {})
      expect(sent[:fields]).to include(failure_kind: "processor", error_message: "test.patch of the saved report is gone")
      expect(gone?(paths)).to be(true)
    end
  end

  describe "lock" do
    it "stops when the box is busy" do
      lock.busy = true
      out = run_job
      expect(out.kind).to eq(:stopped)
      expect(out.error).to include("another triage job")
      expect(said).to include(a_string_including("box is busy"))
      expect(stop.set?).to be(true)
      expect(quota.reads).to eq(0)
      expect(client.claimed).to eq(0)
    end

    it "holds the lock from the quota check to the upload" do
      expect(run_job.kind).to eq(:done)
      expect(events).to eq(%i[hold quota claim job submit unhold])
      expect(lock.roots.uniq).to eq([ root ])
    end
  end

  describe "shared crew" do
    let(:crew) { Triage::Processor::Crew.new(drain: stop) }

    def pair(**opts) = Array.new(2) { worker(crew:, **opts) }

    it "refuses a crew whose drain is not its stop flag" do
      expect { worker(crew: Triage::Processor::Crew.new) }
        .to raise_error(ArgumentError, "crew.drain must be the stop flag")
    end

    def enqueue(count, **report_opts)
      client.claims = Array.new(count) { |i| claim_for(60 + i) }
      steps.concat(Array.new(count) { report(**report_opts) })
    end

    it "counts refusals across workers" do
      enqueue(3)
      client.submit_error = Lineage::Processor::Client::Conflict.new("409: not claimed")
      w1, w2 = pair
      outs = [ w1, w2, w1 ].map(&:run_one)
      expect(outs.map(&:kind)).to eq(%i[refused refused stopped])
      expect(said).to include("3 runs refused in a row, stopping")
      expect([ crew.drain.set?, crew.stop.set? ]).to eq([ true, false ])
    end

    it "counts failed runs across workers" do
      enqueue(5, failure_kind: "verify")
      client.reply = { "status" => "failed", "error" => "verify: x" }
      w1, w2 = pair
      outs = [ w1, w2, w1, w2, w1 ].map(&:run_one)
      expect(outs.map(&:kind)).to eq(%i[done done done done stopped])
      expect(said).to include("5 failed runs in a row, stopping: look at them before going on")
      expect([ crew.drain.set?, crew.stop.set? ]).to eq([ true, false ])
    end

    it "counts failure kinds across workers" do
      enqueue(3, failure_kind: "agent")
      client.reply = { "status" => "failed", "error" => "agent: x" }
      w1, w2 = pair
      outs = [ w1, w2, w1 ].map(&:run_one)
      expect(outs.map(&:kind)).to eq(%i[done done stopped])
      expect(said).to include("3 agent failures in a row, stopping")
      expect([ crew.drain.set?, crew.stop.set? ]).to eq([ true, false ])
    end

    it "checks the sandbox once for the crew and says it once" do
      sandbox = Triage::Processor::SandboxCheck
      result = sandbox::Result.new(facts: sandbox::WANTED.dup, answer: "", denied: 1, stderr: "")
      enqueue(2)
      check = -> { events << :sandbox; result }
      pair(sandbox_check: check).each { |w| expect(w.run_one.kind).to eq(:done) }
      expect(events.count(:sandbox)).to eq(1)
      expect(said.grep(/sandbox holds/).size).to eq(1)
    end

    it "says missing buckets once for the crew" do
      quota.missing_ids = [ "3p-weekly" ]
      enqueue(2)
      pair.each { |w| expect(w.run_one.kind).to eq(:done) }
      expect(said.grep(/3p-weekly/).size).to eq(1)
    end

    it "says once for the crew that parked jobs stay on disk" do
      park(40)
      client.claims = [ nil, nil ]
      pair.each { |w| expect(w.run_one.kind).to eq(:empty) }
      expect(said.grep(/parked job\(s\) stay on disk/).size).to eq(1)
    end

    it "leaves a parked dir in use alone, also past parked_keep_s" do
      busy = park(5, topic_id: 9, age: config.parked_keep_s + 10)
      crew.use(busy.job_dir)
      expect(run_job(crew:).kind).to eq(:done)
      expect(File.file?(busy.parked)).to be(true)
      expect(File.read(File.join(busy.job_dir, "work.txt"))).to eq("kept")
      expect(said).to be_empty
    end

    it "marks its job dir in use while the job runs" do
      seen = []
      step = ->(job) { seen << crew.in_use?(job.paths.job_dir); report }
      expect(run_job([ step ], crew:).kind).to eq(:done)
      park(40)
      expect(run_job([ step ], crew:).kind).to eq(:done)
      expect(jobs.map { |job| job.calls.first.first }).to eq(%i[run resume])
      expect(seen).to eq([ true, true ])
      expect(jobs.map { |job| crew.in_use?(job.paths.job_dir) }).to eq([ false, false ])
    end

    context "under a symlinked root" do
      let(:root) do
        FileUtils.mkdir_p(File.join(tmp, "real"))
        File.join(tmp, "link").tap { |link| File.symlink(File.join(tmp, "real"), link) }
      end

      it "marks an adopted dir in use as the parked list names it" do
        old = park(40)
        seen = nil
        expect(run_job([ ->(_) { seen = crew.in_use?(old.job_dir); report } ], crew:).kind).to eq(:done)
        expect(seen).to be(true)
        expect(crew.in_use?(old.job_dir)).to be(false)
      end
    end

    it "sets stop and drain on low free space" do
      @free = 12.7
      expect(run_job(crew:).kind).to eq(:stopped)
      expect([ crew.drain.set?, crew.stop.set? ]).to eq([ true, true ])
    end

    it "sets only drain on a quota stop" do
      quota.verdicts = [ [ :stop, "weekly limit: 1% left" ] ]
      expect(run_job(crew:).kind).to eq(:stopped)
      expect([ crew.drain.set?, crew.stop.set? ]).to eq([ true, false ])
    end
  end
end
