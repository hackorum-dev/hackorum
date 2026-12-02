#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs one bug thread through the whole triage pipeline locally: no queue, no upload.

require "optparse"

options = { server: ENV["LINEAGE_SERVER"], token: ENV["LINEAGE_API_TOKEN"], on_limit: "stop" }

parser = OptionParser.new do |o|
  o.banner = "Usage: ruby script/triage_one.rb --topic ID [options]"
  o.on("--topic ID", "thread to run (required)") { |v| options[:topic] = v }
  o.on("--server URL", "hackorum base url (default $LINEAGE_SERVER)") { |v| options[:server] = v }
  o.on("--token TOKEN", "api token (default $LINEAGE_API_TOKEN)") { |v| options[:token] = v }
  o.on("--runner NAME", "codex, claude or agy (default from config)") { |v| options[:runner] = v }
  o.on("--effort LEVEL", "low medium high") { |v| options[:effort] = v }
  o.on("--model NAME", "model of the runner") { |v| options[:model] = v }
  o.on("--timeout SEC", Integer, "agent time for the job") { |v| options[:timeout] = v }
  o.on("--on-limit MODE", %w[wait stop], "wait or stop (default stop)") { |v| options[:on_limit] = v }
  o.on("--root PATH", "triage root (default $TRIAGE_ROOT)") { |v| options[:root] = v }
end

usage_error = lambda do |message|
  warn message
  warn parser.help
  exit 2
end

begin
  parser.parse!
rescue OptionParser::ParseError => e
  usage_error.call(e.message)
end

usage_error.call("--topic ID is required and must be digits") unless options[:topic].to_s.match?(/\A\d+\z/)
usage_error.call("server missing: --server or LINEAGE_SERVER") if options[:server].to_s.empty?
usage_error.call("token missing: --token or LINEAGE_API_TOKEN") if options[:token].to_s.empty?

require_relative "../config/environment"

config = begin
  Triage::Processor::Config.load(
    Triage::Processor::Config::DEFAULT_PATH,
    { runner: options[:runner], model: options[:model], effort: options[:effort], turn_timeout_s: options[:timeout],
      on_limit: options[:on_limit] }
  )
rescue Triage::Processor::Config::Error => e
  warn e.message
  exit 2
end

stop = Lineage::Processor::StopFlag.new
signalled = false
say = ->(line) { Triage::Processor::LocalRun.clean(line).each_line { |l| puts l.chomp[0, 300] } }
wiring = Triage::Processor::Wiring.build(
  config:, root: options[:root] || ENV["TRIAGE_ROOT"].presence || abort("no triage root: --root or TRIAGE_ROOT (.env.triage)"),
  server: options[:server], token: options[:token], stop:, say:
)

%w[INT TERM].each do |sig|
  trap(sig) do
    signalled = true
    stop.set!
    wiring.box.abort!
  end
end

say.call("skip_permissions is set: the agent's commands run without agy's sandbox") if config.skip_permissions
code = Triage::Processor::LocalRun.new(wiring:, topic_id: options[:topic].to_i).call
exit(signalled ? 130 : code)
