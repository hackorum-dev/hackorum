#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative "../app/services/triage/box/lock"
require_relative "../app/services/triage/box/container"
require_relative "../app/services/triage/box"

USAGE = <<~TEXT
  Usage: ruby script/triage_box.rb image
         ruby script/triage_box.rb refresh [pgt refresh args]
         ruby script/triage_box.rb matrix JOB_DIR
         ruby script/triage_box.rb run JOB_DIR -- CMD...
TEXT

spawn = ->(argv) { system(*argv) ? 0 : ($?&.exitstatus || 1) }
command, *rest = ARGV

begin
  status =
    case command
    when "image"
      spawn.call([ Triage::Box.engine, "build", "-t", Triage::Box.image, "-f", "triage/Containerfile", "triage" ])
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
rescue Triage::Box::Lock::Busy, Triage::Box::Parked, ArgumentError, RuntimeError => e
  warn "triage_box: #{e.message}"
  exit 1
end
