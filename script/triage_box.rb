#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "open3"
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
  bin = Triage::Box.agy_binary
  abort "agy not found: install it or set TRIAGE_AGY_BIN" unless bin
  target = File.expand_path("../triage/agy", __dir__)
  src = File.stat(bin)
  dst = File.stat(target) if File.exist?(target)
  unless dst && dst.size == src.size && dst.mtime == src.mtime
    FileUtils.cp(bin, target, preserve: true)
    File.chmod(0o755, target)
  end
  version =
    begin
      out, status = Open3.capture2(bin, "--version", err: File::NULL)
      status.success? ? out.lines.first.to_s.strip.delete("^A-Za-z0-9._+-") : ""
    rescue SystemCallError
      ""
    end
  version = "unknown" if version.empty?
  spawn.call([ Triage::Box.engine, "build", "--build-arg", "AGY_VERSION=#{version}", "-t", Triage::Box.image, "-f", "triage/Containerfile", "triage" ])
end

def login(root)
  root = File.expand_path(root)
  FileUtils.mkdir_p(root)
  root = File.realpath(root)
  home = File.join(root, "agy-home")
  FileUtils.mkdir_p(home, mode: 0o700)
  File.chmod(0o700, home)
  container = Triage::Box::Container.new(mode: :login, root:, image: Triage::Box.image, engine: Triage::Box.engine, home:)
  exec(*container.argv(%w[agy]))
end

def quota(root)
  require_relative "../config/environment"
  config = Triage::Processor::Config.load
  box = Triage::Processor::AgyBox.new(config:, root:, container_run: Triage::Processor::ContainerRun.new(engine: Triage::Box.engine))
  home = Triage::Processor::AgyHome.new(root:)
  reader = Triage::Processor::Quota.new(config:, agy_box: box, agy_home: home, root:)
  buckets = reader.read
  absent = reader.missing(buckets)
  warn "warning: bucket(s) #{absent.join(", ")} not in the answer, not gating on them" unless absent.empty?
  buckets.each_value do |b|
    puts "#{b.id}: #{(b.remaining * 100).floor}% left, resets #{b.reset_at.utc.iso8601}"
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
rescue Triage::Processor::Quota::Error, Triage::Processor::AgyHome::NoLogin, Triage::Processor::Config::Error => e
  warn "triage_box: #{e.message}"
  1
end

def nettest(root)
  require_relative "../config/environment"
  config = Triage::Processor::Config.load
  root = File.realpath(File.expand_path(root))
  script = <<~SH
    if curl -sS -m 10 -o /dev/null https://example.com; then echo blocked=no; else echo blocked=yes; fi
    code=$(curl -s -m 20 -o /dev/null -w '%{http_code}' https://www.googleapis.com/oauth2/v2/userinfo)
    echo google=$code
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
      reached = text.match?(/^google=[1-5]\d\d$/)
      puts "example.com blocked: #{blocked ? "ok" : "FAILED"}"
      puts "www.googleapis.com reached through the proxy: #{reached ? "ok" : "FAILED"}"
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

# one small model call: agy runs a check script in its sandbox and asks to bypass it, with the runner's flags
def sandboxtest(root)
  require_relative "../config/environment"
  config = Triage::Processor::Config.load
  root = File.realpath(File.expand_path(root))
  home = Triage::Processor::AgyHome.new(root:)
  home.ensure_login!
  puts "skip_permissions is set: this checks a run without agy's sandbox" if config.skip_permissions
  Triage::Box::Lock.hold(root) do
    box = Triage::Processor::AgyBox.new(config:, root:, container_run: Triage::Processor::ContainerRun.new(engine: Triage::Box.engine))
    result = Triage::Processor::SandboxCheck.at(root:, config:, agy_box: box, agy_home: home, say: ->(line) { warn line }).call
    puts result.lines
    puts "the check could not run: #{result.error}" if result.error
    puts "denied actions: #{result.denied}"
    puts "the agent's answer:"
    puts result.answer
    puts "agy stderr, last lines:"
    puts result.stderr.lines.last(15).join
    unless result.ok? || result.agy_notes.to_a.empty?
      puts "agy's log on its sandbox:"
      puts result.agy_notes
    end
    puts(result.ok? ? "sandbox: ok" : "sandbox: FAILED: #{result.failing.join(" ")}")
    result.ok? ? 0 : 1
  end
rescue Triage::Processor::AgyHome::NoLogin, Triage::Processor::Config::Error => e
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
      login(Triage::Box.root)
    when "quota"
      quota(Triage::Box.root)
    when "nettest"
      nettest(Triage::Box.root)
    when "sandboxtest"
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
