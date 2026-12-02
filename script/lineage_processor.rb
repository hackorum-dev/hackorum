#!/usr/bin/env ruby
# frozen_string_literal: true

# Lineage processor: claims topics from a hackorum server, completes the bundle
# from the local postgres checkout, runs codex, uploads the result. No database.
# --work triage runs the triage agent (codex, claude or agy) in containers under --root instead, one job at a time.

require "optparse"
require "socket"
require "fileutils"

options = {
  server: ENV["LINEAGE_SERVER"], token: ENV["LINEAGE_API_TOKEN"], worker: Socket.gethostname,
  repo: File.expand_path("../postgres", __dir__), jobs_root: nil,
  concurrency: nil, phases: [], timeout: nil, work: "lineage"
}
LINEAGE_PHASES = %w[trailer update discussion full lineage].freeze

OptionParser.new do |o|
  o.banner = "Usage: ruby script/lineage_processor.rb [options]"
  o.on("--server URL", "hackorum base url (default $LINEAGE_SERVER)") { |v| options[:server] = v }
  o.on("--token TOKEN", "api token (default $LINEAGE_API_TOKEN)") { |v| options[:token] = v }
  o.on("--worker NAME", "worker name (default hostname)") { |v| options[:worker] = v }
  o.on("--repo PATH", "postgres checkout (default ./postgres)") { |v| options[:repo] = v }
  o.on("--work KIND", %w[lineage classify triage], "lineage (default), classify or triage") { |v| options[:work] = v }
  o.on("--jobs-root PATH", "job dirs (default tmp/lineage_jobs, tmp/classify_jobs for classify)") { |v| options[:jobs_root] = v }
  o.on("--root PATH", "triage root (default $TRIAGE_ROOT)") { |v| options[:root] = v }
  o.on("--concurrency N", Integer, "parallel codex processes (default 2, triage 1)") { |v| options[:concurrency] = v }
  o.on("--phase NAME", "only claim from this phase, repeatable (lineage: #{LINEAGE_PHASES.join(' ')}; classify: new recheck backfill; triage: requeue first)") { |v| options[:phases] << v }
  o.on("--limit N", Integer, "stop after N jobs") { |v| options[:limit] = v }
  o.on("--runner NAME", "triage: codex, claude or agy (default from config)") { |v| options[:runner] = v }
  o.on("--model NAME", "codex model (classify default: Classify::MODEL; triage: the runner's model)") { |v| options[:model] = v }
  o.on("--effort LEVEL", "codex reasoning effort (classify default: Classify::EFFORT; triage: low medium high)") { |v| options[:effort] = v }
  o.on("--timeout SEC", Integer, "per-topic codex timeout (default 1200, classify 600; triage: agent time per job)") { |v| options[:timeout] = v }
  o.on("--on-limit MODE", %w[wait stop], "triage: wait for the 5-hour limit or stop (default from config)") { |v| options[:on_limit] = v }
  o.on("--clean", "delete job dirs of uploaded runs and exit (triage: every queue run that is not parked)") { options[:clean] = true }
  o.on("--drop-parked", "triage: delete parked jobs and exit") { options[:drop_parked] = true }
  o.on("--stats", "print queue counts and exit") { options[:stats] = true }
end.parse!

triage_only = { drop_parked: "--drop-parked", on_limit: "--on-limit", root: "--root", runner: "--runner" }
  .select { |key, _| options.key?(key) }
if options[:work] != "triage" && triage_only.any?
  abort "#{triage_only.values.join(', ')} only with --work triage"
end

if options[:work] == "triage"
  warn "--jobs-root is ignored for triage, job dirs live under --root" if options[:jobs_root]
  abort "triage runs one job at a time, --concurrency must be 1" if options[:concurrency] && options[:concurrency] != 1
  require_relative "../config/environment"
  bad = options[:phases] - Triage::Queue::PHASES
  abort "invalid phase: #{bad.join(', ')} (valid: #{Triage::Queue::PHASES.join(', ')})" if bad.any?
  root = options[:root] || ENV["TRIAGE_ROOT"].presence
  abort "no triage root: --root or TRIAGE_ROOT (.env.triage)" unless root

  if options[:clean] || options[:drop_parked]
    abort "no triage root at #{root}" unless File.directory?(root)
    root = File.realpath(root)
    remove = lambda do |dir, paths|
      paths.call.remove!
      true
    rescue ArgumentError, SystemCallError, Triage::Processor::Paths::Error => e
      warn "#{dir}: #{e.message}"
      false
    end
    # queue runs only: local-<time> runs of triage_one, nettest and ctl/quota are not ours
    runs = lambda do |base|
      Dir.glob(File.join(root, base, "*", "*")).select do |dir|
        [ dir, File.dirname(dir) ].all? { |d| File.basename(d).match?(/\A\d+\z/) } && File.lstat(dir).directory?
      end
    end
    begin
      Triage::Box::Lock.hold(root) do
        parked = Triage::Box::Lock.parked(root)
        if options[:drop_parked]
          dropped = parked.count { |dir| remove.call(dir, -> { Triage::Processor::Paths.from_job_dir(root, dir) }) }
          puts "dropped #{dropped} parked job(s)"
          parked = Triage::Box::Lock.parked(root)
        end
        if options[:clean]
          removed = (runs.call("jobs") - parked).count do |dir|
            remove.call(dir, -> { Triage::Processor::Paths.from_job_dir(root, dir) })
          end
          removed += runs.call("ctl").count do |dir|
            paths = Triage::Processor::Paths.new(root:, topic_id: File.basename(File.dirname(dir)), run_id: File.basename(dir))
            next false if File.exist?(paths.job_dir) || File.symlink?(paths.job_dir)

            remove.call(dir, -> { paths })
          end
          puts "removed #{removed} run(s), left #{parked.size} parked"
        end
      end
    rescue Triage::Box::Lock::Busy
      abort "a job or a refresh is running"
    end
    exit 0
  end

  abort "server missing: --server or LINEAGE_SERVER" if options[:server].to_s.empty?
  abort "token missing: --token or LINEAGE_API_TOKEN" if options[:token].to_s.empty?

  if options[:stats]
    begin
      client = Triage::Processor::Client.new(server: options[:server], token: options[:token])
      client.queue.each { |phase, c| puts format("%-8s remaining %6d  claimed %3d  done %6d", phase, c["remaining"], c["claimed"], c["done"]) }
    rescue Lineage::Processor::Client::Error => e
      warn "server error: #{e.message}"
      exit 1
    end
    exit 0
  end

  config = begin
    Triage::Processor::Config.load(
      Triage::Processor::Config::DEFAULT_PATH,
      { runner: options[:runner], model: options[:model], effort: options[:effort], turn_timeout_s: options[:timeout],
        on_limit: options[:on_limit] }
    )
  rescue Triage::Processor::Config::Error => e
    abort e.message
  end
  missing = Triage::Processor::Wiring.not_built(root)
  abort missing if missing

  stop = Lineage::Processor::StopFlag.new
  signalled = false
  mutex = Mutex.new
  done = 0
  say = ->(line) { mutex.synchronize { puts line } }
  jobs = Triage::Processor::Wiring.per_job(config:, root:, server: options[:server], token: options[:token], stop:, say:)
  begin
    jobs.set.runner.prepare_home!
  rescue RuntimeError, SystemCallError => e
    abort e.message
  end

  %w[INT TERM].each do |sig|
    trap(sig) do
      signalled = true
      stop.set!
      jobs.set.box.abort!
    end
  end

  say.call("skip_permissions is set: the agent's commands run without agy's sandbox") if config.skip_permissions
  sandbox_check = jobs.set.sandbox_check && -> { jobs.set.sandbox_check.call }
  worker = Triage::Processor::Worker.new(
    client: jobs.set.client, config:, root: jobs.set.root, runner: jobs.runner, quota: jobs.quota,
    job_factory: jobs.job_factory, worker_name: options[:worker], stop:, say:, phases: options[:phases].presence,
    sandbox_check:
  )
  begin
    loop do
      break if options[:limit] && done >= options[:limit]

      outcome = worker.run_one
      jobs.renew!
      done += 1 if outcome.kind == :done
      case outcome.kind
      when :done
        say.call(format("[%d] topic %d run %d: %s %s %s", done, outcome.claim.topic_id, outcome.claim.run_id, outcome.status,
                        outcome.duration_s ? "#{outcome.duration_s.round}s" : "", outcome.error.to_s.lines.first.to_s.strip))
      when :refused
        say.call(format("refused topic %d run %d: %s", outcome.claim.topic_id, outcome.claim.run_id, outcome.error.to_s.lines.first.to_s.strip))
      end
      break unless %i[done refused].include?(outcome.kind)
    end
  rescue => e
    stop.set!
    say.call("worker: #{e.class}: #{e.message}")
  end

  say.call("#{done} jobs uploaded")
  exit 130 if signalled
  exit(stop.set? ? 2 : 0)
end

options[:concurrency] ||= 2
classify = options[:work] == "classify"
options[:jobs_root] ||= File.expand_path("../tmp/#{options[:work]}_jobs", __dir__)
options[:timeout] ||= classify ? 600 : 1200

if options[:clean]
  Dir.glob(File.join(options[:jobs_root], "*", "*", "uploaded")).each { |marker| FileUtils.rm_rf(File.dirname(marker)) }
  puts "cleaned"
  exit 0
end

abort "server missing: --server or LINEAGE_SERVER" if options[:server].to_s.empty?
abort "token missing: --token or LINEAGE_API_TOKEN" if options[:token].to_s.empty?
abort "concurrency must be positive" if options[:concurrency] <= 0
require_relative "../config/environment"

if classify
  options[:model] ||= Classify::MODEL
  options[:effort] ||= Classify::EFFORT
end

valid_phases = classify ? Classify::Queue::PHASES : LINEAGE_PHASES
bad = options[:phases] - valid_phases
abort "invalid phase: #{bad.join(', ')} (valid: #{valid_phases.join(', ')})" if bad.any?

client = Lineage::Processor::Client.new(server: options[:server], token: options[:token],
                                        prefix: classify ? "/api/classify" : "/api/lineage")

if options[:stats]
  begin
    client.queue.each { |phase, c| puts format("%-8s remaining %6d  claimed %3d  done %6d", phase, c["remaining"], c["claimed"], c["done"]) }
  rescue Lineage::Processor::Client::Error => e
    warn "server error: #{e.message}"
    exit 1
  end
  exit 0
end

abort "postgres checkout not found at #{options[:repo]}" unless classify || File.directory?(File.join(options[:repo], ".git"))

stop = Lineage::Processor::StopFlag.new
signalled = false
runners = []
mutex = Mutex.new
done = 0
in_flight = 0
say = ->(line) { mutex.synchronize { puts line } }

%w[INT TERM].each do |sig|
  trap(sig) do
    signalled = true
    stop.set!
    runners.each(&:abort!)
  end
end

new_runner = if classify
  -> { Classify.runner(model: options[:model], effort: options[:effort], timeout: options[:timeout]) }
else
  -> { Lineage::CodexRunner.new(repo_path: options[:repo], model: options[:model], effort: options[:effort], timeout: options[:timeout]) }
end
begin
  new_runner.call.prepare_home!
rescue RuntimeError => e
  abort e.message
end

threads = options[:concurrency].times.map do |i|
  Thread.new do
    runner = new_runner.call
    mutex.synchronize { runners << runner }
    worker = Lineage::Processor::Worker.new(client: client, runner: runner, repo_path: options[:repo],
                                            jobs_root: options[:jobs_root], worker_name: "#{options[:worker]}-#{i}",
                                            phases: options[:phases].presence, stop: stop, say: say,
                                            completer: classify ? Classify::NoopCompleter : nil)
    loop do
      claimed = mutex.synchronize do
        next false if options[:limit] && done + in_flight >= options[:limit]
        in_flight += 1
        true
      end
      break unless claimed
      outcome = begin
        worker.run_one
      rescue Exception
        mutex.synchronize { in_flight -= 1 }
        raise
      end
      n = mutex.synchronize do
        in_flight -= 1
        done += 1 if outcome.kind == :done
        done
      end
      case outcome.kind
      when :done
        say.call(format("[%d] topic %d run %d: %s %s %s", n, outcome.claim.topic_id, outcome.claim.run_id, outcome.status,
                        outcome.duration_s ? "#{outcome.duration_s.round}s" : "", outcome.error.to_s.lines.first.to_s.strip))
      when :refused
        say.call(format("refused topic %d run %d: %s", outcome.claim.topic_id, outcome.claim.run_id, outcome.error.to_s.lines.first.to_s.strip))
      end
      break unless %i[done refused].include?(outcome.kind)
    end
  rescue => e
    stop.set!
    say.call("worker #{i}: #{e.class}: #{e.message}")
  end
end
threads.each(&:join)

say.call("#{done} jobs uploaded")
exit 130 if signalled
exit(stop.set? ? 2 : 0)
