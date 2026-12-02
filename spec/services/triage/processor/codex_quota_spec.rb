require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::CodexQuota do
  let(:tmp) { Dir.mktmpdir }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "codex") }
  let(:home) { Triage::Processor::CodexHome.new(root: tmp) }
  let(:quota) { described_class.new(config: config, codex_home: home, root: tmp) }
  let(:now) { Time.utc(2026, 12, 1, 15, 0, 0) }
  let(:sessions) { File.join(home.path, "sessions", "2026", "12", "01") }

  before { FileUtils.mkdir_p(sessions) }
  after { FileUtils.rm_rf(tmp) }

  def limits(primary: nil, secondary: nil)
    { "limit_id" => "codex", "primary" => primary, "secondary" => secondary }
  end

  def window(used, minutes, reset)
    { "used_percent" => used, "window_minutes" => minutes, "resets_at" => reset.to_i }
  end

  def event(rate_limits)
    JSON.generate(timestamp: "2026-12-01T14:00:00Z", type: "event_msg",
                  payload: { type: "token_count", info: nil, rate_limits: rate_limits })
  end

  def session(name, lines, mtime: now)
    path = File.join(sessions, name)
    File.write(path, lines.join("\n") + "\n")
    File.utime(mtime, mtime, path)
    path
  end

  it "has no buckets without a sessions dir" do
    FileUtils.rm_rf(File.join(home.path, "sessions"))
    expect(quota.read).to eq({})
    expect(quota.decide({}, now: now)).to eq([ :go ])
    expect(quota.missing({})).to eq([])
  end

  it "reads a lone weekly primary" do
    session("rollout-a.jsonl", [ event(limits(primary: window(1.0, 10_080, 1_796_753_160))) ])
    bucket = quota.read.fetch("primary")
    expect(bucket.remaining).to be_within(1e-9).of(0.99)
    expect(bucket.window_minutes).to eq(10_080)
    expect(bucket.reset_at).to eq(Time.at(1_796_753_160).utc)
  end

  it "uses the newest file and its last token_count" do
    session("rollout-old.jsonl", [ event(limits(primary: window(99, 300, now + 600))) ], mtime: now - 7200)
    session("rollout-new.jsonl", [ event(limits(primary: window(50, 300, now + 600))), event(limits(primary: window(10, 300, now + 600))) ])
    expect(quota.read["primary"].remaining).to be_within(1e-9).of(0.9)
  end

  it "prefers a newer day directory" do
    other = File.join(home.path, "sessions", "2026", "11", "30")
    FileUtils.mkdir_p(other)
    File.write(File.join(other, "rollout-x.jsonl"), event(limits(primary: window(99, 300, now + 600))) + "\n")
    session("rollout-new.jsonl", [ event(limits(primary: window(10, 300, now + 600))) ])
    expect(quota.read["primary"].remaining).to be_within(1e-9).of(0.9)
  end

  it "skips symlinked files" do
    target = File.join(tmp, "elsewhere.jsonl")
    File.write(target, event(limits(primary: window(99, 300, now + 600))) + "\n")
    File.symlink(target, File.join(sessions, "rollout-link.jsonl"))
    expect(quota.read).to eq({})
  end

  it "skips symlinked directories" do
    elsewhere = File.join(tmp, "elsewhere")
    FileUtils.mkdir_p(File.join(elsewhere, "01"))
    File.write(File.join(elsewhere, "01", "rollout-x.jsonl"), event(limits(primary: window(99, 300, now + 600))) + "\n")
    FileUtils.rm_rf(File.join(home.path, "sessions"))
    FileUtils.mkdir_p(File.join(home.path, "sessions", "2026"))
    File.symlink(elsewhere, File.join(home.path, "sessions", "2026", "12"))
    expect(quota.read).to eq({})
  end

  it "skips malformed and unrelated lines" do
    session("rollout-a.jsonl", [
      event(limits(primary: window(20, 300, now + 600))),
      "{not json rate_limits",
      JSON.generate(payload: { type: "token_count", rate_limits: "x" }),
      JSON.generate(payload: { type: "other", rate_limits: limits(primary: window(99, 300, now)) }),
      event(limits(primary: { "used_percent" => "x", "window_minutes" => 300, "resets_at" => 1 }))
    ])
    expect(quota.read["primary"].remaining).to be_within(1e-9).of(0.8)
  end

  it "reads only the tail of a big file" do
    filler = JSON.generate(type: "response_item", text: "x" * 1000)
    lines = Array.new(1200) { filler } + [ event(limits(primary: window(30, 300, now + 600))) ]
    session("rollout-a.jsonl", lines)
    expect(quota.read["primary"].remaining).to be_within(1e-9).of(0.7)
  end

  describe "#decide" do
    def decide(primary: nil, secondary: nil)
      path = session("rollout-a.jsonl", [ event(limits(primary: primary, secondary: secondary)) ])
      result = quota.decide(quota.read, now: now)
      File.delete(path)
      result
    end

    it "goes when plenty is left" do
      expect(decide(primary: window(10, 300, now + 600), secondary: window(10, 10_080, now + 86_400))).to eq([ :go ])
    end

    it "stops on a low weekly bucket" do
      reset = now + 86_400
      result = decide(primary: window(10, 300, now + 600), secondary: window(98, 10_080, reset))
      expect(result).to eq([ :stop, "weekly limit: 2% left, resets #{reset.iso8601}" ])
    end

    it "judges a lone weekly primary by its window" do
      expect(decide(primary: window(99, 10_080, now + 86_400)).first).to eq(:stop)
    end

    it "judges any window over 5 hours as weekly" do
      expect(decide(primary: window(99, 1440, now + 3600)).first).to eq(:stop)
    end

    it "waits on a low 5-hour bucket until its reset" do
      reset = now + 1800
      result = decide(primary: window(95, 300, reset), secondary: window(10, 10_080, now + 86_400))
      expect(result).to eq([ :wait, reset + 60, "5-hour limit: 5% left, resets #{reset.iso8601}" ])
    end

    it "caps the wait" do
      result = decide(primary: window(95, 300, now + 10 * 3600))
      expect(result[1]).to eq(now + Triage::Processor::Quota::MAX_WAIT_S)
    end

    it "goes when the reset is in the past" do
      expect(decide(primary: window(99, 300, now - 60), secondary: window(99, 10_080, now - 60))).to eq([ :go ])
    end
  end
end
