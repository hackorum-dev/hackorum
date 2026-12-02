require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Processor::Quota do
  let(:tmp) { Dir.mktmpdir }
  let(:config) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "agy") }
  let(:agy_home) { Triage::Processor::AgyHome.new(root: tmp) }
  let(:fixture) { Rails.root.join("spec/fixtures/triage/agy/usage.json").read }
  let(:result) { Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 1.0) }
  let(:calls) { [] }
  let(:output) { fixture }
  let(:box) do
    calls = self.calls
    output = -> { self.output }
    result = -> { self.result }
    Class.new do
      define_method(:run) do |**kw|
        calls << kw
        text = output.call
        File.write(kw[:out], text) if text
        result.call
      end
    end.new
  end
  let(:quota) { described_class.new(config: config, agy_box: box, agy_home: agy_home, root: tmp) }
  let(:now) { Time.utc(2026, 12, 1, 15, 0, 0) }

  def put_token
    path = File.join(agy_home.master, Triage::Processor::AgyHome::TOKEN)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(token: { access_token: "ya29.fake-access-token-0123456789", refresh_token: "1//fake-refresh-token-0123456789" }))
    File.chmod(0o600, path)
  end

  def bucket(id, remaining, reset_at = now + 3600)
    described_class::Bucket.new(id, remaining, reset_at)
  end

  def buckets(five: 0.9, weekly: 0.9, reset: now + 3600)
    { "3p-5h" => bucket("3p-5h", five, reset), "3p-weekly" => bucket("3p-weekly", weekly, reset + 86_400) }
  end

  before { put_token }
  after { FileUtils.rm_rf(tmp) }

  describe ".parse" do
    it "reads the buckets of the fixture" do
      result = described_class.parse(fixture)
      expect(result.keys).to contain_exactly("gemini-weekly", "gemini-5h", "3p-weekly", "3p-5h")
      expect(result["3p-5h"].remaining).to be_within(1e-6).of(0.9906056)
      expect(result["3p-5h"].reset_at).to eq(Time.utc(2026, 12, 1, 19, 13, 53))
      expect(result["3p-5h"].reset_at).to be_utc
      expect(result["3p-weekly"].remaining).to be_within(1e-6).of(0.9953028)
    end

    def doc(*buckets) = JSON.generate(command: { data: { groups: [ { buckets: buckets } ] } })

    it "skips buckets with missing or bad fields" do
      text = doc(
        { id: "a", remaining_fraction: 0.5 },
        { id: "b", remaining_fraction: "x", reset_time: "2026-12-01T19:00:00Z" },
        { id: "c", remaining_fraction: 0.5, reset_time: "nonsense" },
        { remaining_fraction: 0.5, reset_time: "2026-12-01T19:00:00Z" },
        { id: "d", remaining_fraction: 0.5, reset_time: "2026-12-01T19:00:00Z" }
      )
      expect(described_class.parse(text).keys).to eq([ "d" ])
    end

    it "clamps the fraction" do
      text = doc(
        { id: "hi", remaining_fraction: 1.7, reset_time: "2026-12-01T19:00:00Z" },
        { id: "lo", remaining_fraction: -0.2, reset_time: "2026-12-01T19:00:00Z" }
      )
      result = described_class.parse(text)
      expect(result["hi"].remaining).to eq(1.0)
      expect(result["lo"].remaining).to eq(0.0)
    end

    it "keeps the lower remaining for a duplicate id" do
      text = doc(
        { id: "a", remaining_fraction: 0.5, reset_time: "2026-12-01T19:00:00Z" },
        { id: "a", remaining_fraction: 0.2, reset_time: "2026-12-01T20:00:00Z" },
        { id: "a", remaining_fraction: 0.8, reset_time: "2026-12-01T21:00:00Z" }
      )
      result = described_class.parse(text)
      expect(result["a"].remaining).to eq(0.2)
      expect(result["a"].reset_at).to eq(Time.utc(2026, 12, 1, 20))
    end

    it "raises when there are no buckets" do
      expect { described_class.parse("{}") }.to raise_error(described_class::Error, /no quota buckets/)
      expect { described_class.parse(doc({ id: "a" })) }.to raise_error(described_class::Error, /no quota buckets/)
    end

    it "raises Quota::Error for odd shapes" do
      [
        '{"command":"x"}', '{"command":[1]}', '{"command":{"data":[]}}', '{"command":{"data":{"groups":{}}}}',
        '{"command":{"data":{"groups":["x"]}}}', '{"command":{"data":{"groups":[{"buckets":"x"}]}}}'
      ].each do |text|
        expect { described_class.parse(text) }.to raise_error(described_class::Error, /no quota buckets/)
      end
    end

    it "raises for non-JSON and non-objects" do
      expect { described_class.parse("nope") }.to raise_error(described_class::Error)
      expect { described_class.parse("[]") }.to raise_error(described_class::Error)
    end
  end

  describe "#read" do
    it "returns the buckets of the output" do
      expect(quota.read.keys).to include("3p-5h", "3p-weekly")
    end

    it "runs the container with the quota arguments" do
      quota.read
      expect(calls.size).to eq(1)
      kw = calls.first
      expect(kw).to include(
        mode: :quota,
        cmd: [ "agy", "-p", "/usage", "--output-format", "json", "--print-timeout", "60s" ],
        home: agy_home.master, name: "triage-quota", timeout: 120,
        out: File.join(tmp, "ctl/quota/usage.json"), err: File.join(tmp, "ctl/quota/stderr.txt"),
        proxy_dir: File.join(tmp, "ctl/quota/proxy")
      )
      expect(File.stat(File.join(tmp, "ctl/quota")).mode & 0o777).to eq(0o700)
    end

    it "checks the login before the container" do
      File.delete(File.join(agy_home.master, Triage::Processor::AgyHome::TOKEN))
      expect { quota.read }.to raise_error(Triage::Processor::AgyHome::NoLogin)
      expect(calls).to be_empty
    end

    it "raises when the run timed out" do
      allow(self).to receive(:result).and_return(Triage::Processor::ContainerRun::Result.new(exit_code: 137, timed_out: true, aborted: false, duration_s: 120.0))
      expect { quota.read }.to raise_error(described_class::Error, /timed out/)
    end

    it "raises when the run was aborted" do
      allow(self).to receive(:result).and_return(Triage::Processor::ContainerRun::Result.new(exit_code: nil, timed_out: false, aborted: true, duration_s: 1.0))
      expect { quota.read }.to raise_error(described_class::Error, /aborted/)
    end

    it "raises for non-JSON output" do
      allow(self).to receive(:output).and_return("hello")
      expect { quota.read }.to raise_error(described_class::Error)
    end

    it "names the exit code and the first stderr line for non-JSON output" do
      allow(self).to receive(:output).and_return("")
      allow(self).to receive(:result).and_return(Triage::Processor::ContainerRun::Result.new(exit_code: 3, timed_out: false, aborted: false, duration_s: 1.0))
      box_run = box.method(:run)
      allow(box).to receive(:run) do |**kw|
        box_run.call(**kw)
        File.write(kw[:err], "\n  \nAGY_ERROR: bad\nsecond\n")
        self.result
      end
      expect { quota.read }.to raise_error(described_class::Error, "quota output is not JSON (exit 3): AGY_ERROR: bad")
    end

    it "raises NoLogin when stderr matches the auth pattern and there is no JSON" do
      allow(self).to receive(:output).and_return(nil)
      box_run = box.method(:run)
      allow(box).to receive(:run) do |**kw|
        box_run.call(**kw)
        File.write(kw[:err], "URL to log in: https://x\n")
        self.result
      end
      expect { quota.read }.to raise_error(Triage::Processor::AgyHome::NoLogin)
    end

    it "raises with a fixed text for an empty error" do
      allow(self).to receive(:output).and_return(JSON.generate(status: "ERROR", error: ""))
      expect { quota.read }.to raise_error(described_class::Error, "agy reported an error")
    end

    it "raises for a JSON array" do
      allow(self).to receive(:output).and_return("[1]")
      expect { quota.read }.to raise_error(described_class::Error)
    end

    it "raises when there is no output file" do
      allow(self).to receive(:output).and_return(nil)
      expect { quota.read }.to raise_error(described_class::Error)
    end

    it "raises for output over 1 MB" do
      allow(self).to receive(:output).and_return("#{' ' * (1024 * 1024)}{}")
      expect { quota.read }.to raise_error(described_class::Error, /too large/)
    end

    it "raises for output that is a symlink" do
      target = File.join(tmp, "target.json")
      File.write(target, fixture)
      allow(self).to receive(:output).and_return(nil)
      box_run = box.method(:run)
      allow(box).to receive(:run) do |**kw|
        box_run.call(**kw)
        File.symlink(target, kw[:out])
        result
      end
      expect { quota.read }.to raise_error(described_class::Error)
    end

    context "with status ERROR" do
      let(:error_result) { JSON.parse(Rails.root.join("spec/fixtures/triage/agy/stream_no_login.jsonl").read.lines.last).fetch("result") }

      it "raises NoLogin for the auth text" do
        allow(self).to receive(:output).and_return(JSON.generate(error_result))
        expect { quota.read }.to raise_error(Triage::Processor::AgyHome::NoLogin, /task triage-login/)
      end

      it "raises Quota::Error for another text, cut to one line" do
        allow(self).to receive(:output).and_return(JSON.generate(status: "ERROR", error: "boom\n#{'x' * 500}"))
        expect { quota.read }.to raise_error(described_class::Error) { |e|
          expect(e.message).to start_with("boom")
          expect(e.message).not_to include("\n")
          expect(e.message.size).to be <= 320
        }
      end

      it "uses stderr when the JSON has no error text" do
        allow(self).to receive(:output).and_return(JSON.generate(status: "ERROR"))
        box_run = box.method(:run)
        allow(box).to receive(:run) do |**kw|
          box_run.call(**kw)
          File.write(kw[:err], "URL to log in: https://x")
          result
        end
        expect { quota.read }.to raise_error(Triage::Processor::AgyHome::NoLogin)
      end
    end
  end

  describe "#decide" do
    it "goes when both are healthy" do
      expect(quota.decide(buckets, now: now)).to eq([ :go ])
    end

    it "goes when neither bucket is reported" do
      expect(quota.decide({}, now: now)).to eq([ :go ])
      expect(quota.decide({ "gemini-5h" => bucket("gemini-5h", 0.0) }, now: now)).to eq([ :go ])
    end

    it "judges a bucket that is reported without the other" do
      expect(quota.decide({ "3p-weekly" => bucket("3p-weekly", 0.01) }, now: now).first).to eq(:stop)
      expect(quota.decide({ "3p-5h" => bucket("3p-5h", 0.05) }, now: now).first).to eq(:wait)
      expect(quota.decide({ "3p-weekly" => bucket("3p-weekly", 0.5) }, now: now)).to eq([ :go ])
      expect(quota.decide({ "3p-5h" => bucket("3p-5h", 0.5) }, now: now)).to eq([ :go ])
    end

    it "goes at exactly the minimums" do
      expect(quota.decide(buckets(five: config.min_5h, weekly: config.min_weekly), now: now)).to eq([ :go ])
    end

    it "waits for the 5-hour reset plus 60 seconds" do
      reset = now + 3600
      decision = quota.decide(buckets(five: 0.10, reset: reset), now: now)
      expect(decision[0]).to eq(:wait)
      expect(decision[1]).to eq(reset + 60)
      expect(decision[2]).to eq("5-hour limit: 10% left, resets #{reset.iso8601}")
    end

    it "caps the wait for a far reset time" do
      decision = quota.decide(buckets(five: 0.10, reset: now + (10 * 365 * 86_400)), now: now)
      expect(decision[1]).to eq(now + described_class::MAX_WAIT_S)
      expect(decision[2]).to include((now + (10 * 365 * 86_400)).iso8601)
    end

    it "rounds the percent down" do
      expect(quota.decide(buckets(five: 0.149), now: now)[2]).to start_with("5-hour limit: 14% left")
    end

    it "retries later when the 5-hour reset is not in the future" do
      reset = now - 10
      decision = quota.decide(buckets(five: 0.0, reset: reset), now: now)
      expect(decision[0]).to eq(:wait)
      expect(decision[1]).to eq(now + config.limit_retry_s)
    end

    it "stops when the weekly limit is low" do
      weekly_reset = now + 3600 + 86_400
      decision = quota.decide(buckets(weekly: 0.0149), now: now)
      expect(decision).to eq([ :stop, "weekly limit: 1% left, resets #{weekly_reset.iso8601}" ])
    end

    it "lets the weekly rule win" do
      expect(quota.decide(buckets(five: 0.0, weekly: 0.0), now: now).first).to eq(:stop)
    end
  end

  describe "#missing" do
    it "lists the configured ids not in the answer" do
      expect(quota.missing(buckets)).to eq([])
      expect(quota.missing({ "3p-weekly" => bucket("3p-weekly", 1.0) })).to eq([ "3p-5h" ])
      expect(quota.missing({})).to eq([ "3p-5h", "3p-weekly" ])
    end
  end
end
