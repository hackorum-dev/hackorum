#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "open3"
require "shellwords"
# the whole namespace: Zeitwerk skips triage.rb once Triage is defined
require_relative "../app/services/triage"
require_relative "../app/services/triage/box/lock"
require_relative "../app/services/triage/box/container"
require_relative "../app/services/triage/box"

USAGE = <<~TEXT
  Usage: ruby script/triage_box.rb image
         ruby script/triage_box.rb refresh [pgt refresh args]
         ruby script/triage_box.rb matrix JOB_DIR
         ruby script/triage_box.rb run JOB_DIR -- CMD...
         ruby script/triage_box.rb login
         ruby script/triage_box.rb quota
         ruby script/triage_box.rb nettest
         ruby script/triage_box.rb sandboxtest
TEXT

def build_image(spawn)
  Triage::Box.build_image(spawn, context: File.expand_path("../triage", __dir__))
end

# the members a run with the configured runner would use, without a server
def wiring(config, root)
  Triage::Processor::Wiring.build(config:, root:, server: nil, token: nil, stop: Lineage::Processor::StopFlag.new,
                                  say: ->(line) { warn line })
end

# before any rescue that names the app's classes, so a failing load shows its own error
def load_app
  require_relative "../config/environment"
rescue LoadError, StandardError => e
  warn "triage_box: the app does not load (run it with bundle exec, as the tasks do): #{e.class}: #{e.message}"
  exit 1
end

def login(root)
  config = Triage::Processor::Config.load
  root = File.expand_path(root)
  FileUtils.mkdir_p(root)
  root = File.realpath(root)
  case config.runner
  when "codex"
    codex_home = Triage::Processor::CodexHome.new(root:)
    home = codex_home.path
    # the login is a codex run too
    codex_home.write_config!
    cmd = codex_home.login_argv
    home_env = Triage::CodexRunner::HOME_ENV
  when "claude"
    claude_home = Triage::Processor::ClaudeHome.new(root:)
    home = claude_home.path
    cmd = claude_home.login_argv
    home_env = Triage::ClaudeRunner::HOME_ENV
  else
    home = File.join(root, "agy-home")
    FileUtils.mkdir_p(home, mode: 0o700)
    cmd = %w[agy]
    home_env = "HOME"
  end
  File.chmod(0o700, home)
  container = Triage::Box::Container.new(mode: :login, root:, image: Triage::Box.image, engine: Triage::Box.engine, home:,
                                         home_env:)
  exec(*container.argv(cmd))
rescue Triage::Processor::Config::Error => e
  warn "triage_box: #{e.message}"
  1
end

def quota(root)
  config = Triage::Processor::Config.load
  set = wiring(config, root)
  windowed = %w[codex claude].include?(config.runner)
  set.home.ensure_login!
  reader = set.quota
  buckets = reader.read
  if windowed && buckets.empty?
    puts(config.runner == "codex" ? "no codex session yet: go" : "no claude limits recorded yet: go")
    return 0
  end
  absent = reader.missing(buckets)
  warn "warning: bucket(s) #{absent.join(", ")} not in the answer, not gating on them" unless absent.empty?
  buckets.each_value do |b|
    window = windowed ? ", #{b.window_minutes} min window" : ""
    puts "#{b.id}#{window}: #{(b.remaining * 100).floor}% left, resets #{b.reset_at.utc.iso8601}"
  end
  decision = reader.decide(buckets)
  puts(
    case decision.first
    when :go then "go"
    when :wait then "wait until #{decision[1].utc.iso8601}: #{decision[2]}"
    else "stop: #{decision[1]}"
    end
  )
  0
rescue Triage::Processor::Quota::Error, Triage::Processor::NoLogin, Triage::Processor::Config::Error => e
  warn "triage_box: #{e.message}"
  1
end

# example.com must be blocked and the first host of the runner's allow list reached, with any HTTP status
def nettest(root)
  config = Triage::Processor::Config.load
  root = File.realpath(File.expand_path(root))
  host = config.allow_hosts.first
  script = <<~SH
    if curl -sS -m 10 -o /dev/null https://example.com; then echo blocked=no; else echo blocked=yes; fi
    code=$(curl -s -m 20 -o /dev/null -w '%{http_code}' #{Shellwords.escape("https://#{host}/")})
    echo reached=$code
  SH
  Triage::Box::Lock.hold(root) do
    stamp = Time.now.to_i
    paths = Triage::Processor::Paths.new(root:, topic_id: "nettest", run_id: stamp.to_s).create!
    begin
      Dir.mkdir(paths.home, 0o700)
      File.write(paths.env_file, "{}")
      box = Triage::Processor::AgyBox.new(config:, root:, container_run: Triage::Processor::ContainerRun.new(engine: Triage::Box.engine))
      out = File.join(paths.ctl_dir, "nettest.out")
      err = File.join(paths.ctl_dir, "nettest.err")
      ran = box.run(mode: :agent, cmd: [ "sh", "-c", script ], home: paths.home, name: "triage-nettest-#{stamp}", timeout: 120,
                    out:, err:, proxy_dir: paths.proxy_dir, job_dir: paths.job_dir, env_file: paths.env_file)
      puts "container did not exit normally (timed out or aborted)" if ran.exit_code.nil?
      text = File.exist?(out) ? File.read(out) : ""
      puts text
      warn File.read(err).lines.last(10).join if File.exist?(err) && !ran.exit_code.to_i.zero?
      log = File.join(paths.proxy_dir, "proxy.log")
      puts "proxy log:"
      puts(File.exist?(log) ? File.read(log) : "(none)")
      blocked = text.include?("blocked=yes")
      reached = text.match?(/^reached=[1-5]\d\d$/)
      puts "example.com blocked: #{blocked ? "ok" : "FAILED"}"
      puts "#{host} reached through the proxy: #{reached ? "ok" : "FAILED"}"
      blocked && reached ? 0 : 1
    ensure
      begin
        paths.remove!
      rescue StandardError => e
        warn "triage_box: not removed: #{e.message}"
      end
    end
  end
rescue Triage::Processor::Config::Error => e
  warn "triage_box: #{e.message}"
  1
end

# the runner's sandbox runs a check script with the runner's flags: codex directly, agy and claude in one small model
# call that also asks to bypass it
def sandboxtest(root)
  config = Triage::Processor::Config.load
  root = File.realpath(File.expand_path(root))
  codex = config.runner == "codex"
  set = wiring(config, root)
  set.home.ensure_login!
  puts "skip_permissions is set: this checks a run without agy's sandbox" if config.skip_permissions
  Triage::Box::Lock.hold(root) do
    check = Triage::Processor::Wiring.sandbox_check_for(config:, root: set.root, box: set.box, home: set.home,
                                                        say: ->(line) { warn line })
    result = check.call
    puts result.lines
    puts "the check could not run: #{result.error}" if result.error
    if codex
      puts "the script's output:"
    else
      puts "denied actions: #{result.denied}"
      puts "the agent's answer:"
    end
    puts result.answer
    puts "#{config.runner} stderr, last lines:"
    puts result.stderr.lines.last(15).join
    unless result.ok? || result.notes.to_a.empty?
      puts(config.runner == "agy" ? "agy's log on its sandbox:" : "#{config.runner}'s stderr on its sandbox:")
      puts result.notes
    end
    puts(result.ok? ? "sandbox: ok" : "sandbox: FAILED: #{result.failing.join(" ")}")
    result.ok? ? 0 : 1
  end
rescue Triage::Processor::NoLogin, Triage::Processor::Config::Error => e
  warn "triage_box: #{e.message}"
  1
end

spawn = ->(argv) { system(*argv) ? 0 : ($?&.exitstatus || 1) }
command, *rest = ARGV

begin
  status =
    case command
    when "image"
      build_image(spawn)
    when "login"
      load_app
      login(Triage::Box.root)
    when "quota"
      load_app
      quota(Triage::Box.root)
    when "nettest"
      load_app
      nettest(Triage::Box.root)
    when "sandboxtest"
      load_app
      sandboxtest(Triage::Box.root)
    when "refresh"
      Triage::Box.refresh!(rest, spawn:)
    when "matrix"
      raise ArgumentError, "matrix needs JOB_DIR" unless rest.size == 1
      Triage::Box.mechanical!(rest.first, %w[pgt matrix], spawn:)
    when "run"
      job_dir, sep, *cmd = rest
      raise ArgumentError, "usage: run JOB_DIR -- CMD..." unless job_dir && sep == "--" && !cmd.empty?
      Triage::Box.mechanical!(job_dir, cmd, spawn:)
    else
      warn USAGE
      exit 2
    end
  exit status
rescue Triage::Box::Lock::Busy, Triage::Box::Parked, ArgumentError, RuntimeError, SystemCallError => e
  warn "triage_box: #{e.message}"
  exit 1
end
