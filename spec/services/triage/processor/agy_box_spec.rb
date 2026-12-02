require "rails_helper"

RSpec.describe Triage::Processor::AgyBox do
  let(:log) { [] }
  let(:root) { Dir.mktmpdir }
  let(:config) { Triage::Processor::Config.load }
  let(:result) { Triage::Processor::ContainerRun::Result.new(exit_code: 0, timed_out: false, aborted: false, duration_s: 1.0) }
  let(:container_run) do
    Class.new do
      attr_reader :log, :aborted

      def initialize(log, result, error)
        @log = log
        @result = result
        @error = error
      end

      def call(argv, **kw)
        @log << [ :call, argv, kw ]
        raise @error if @error
        @result
      end

      def abort!
        @aborted = true
      end
    end
  end
  let(:error) { nil }
  let(:fake_run) { container_run.new(log, result, error) }
  let(:proxy_class) do
    Class.new do
      define_singleton_method(:log) { @log }
      define_singleton_method(:log=) { |v| @log = v }
      singleton_class.attr_accessor :fail_start
      def self.new(**kw)
        log << [ :new, kw ]
        super()
      end

      def start
        self.class.log << [ :start ]
        raise "no socket" if self.class.fail_start
      end
      def stop = self.class.log << [ :stop ]
    end.tap { |k| k.log = log }
  end
  let(:proxy_dir) { File.join(root, "proxy") }
  let(:box) { described_class.new(config:, root:, container_run: fake_run, engine: "podman", image: "img", proxy_class:) }
  let(:args) do
    { mode: :agent, cmd: [ "agy" ], home: "/h/home", name: "triage-1", timeout: 30, out: "/o", err: "/e",
      proxy_dir:, job_dir: "/j/job", env_file: "/j/env.json" }
  end

  after { FileUtils.remove_entry(root) }

  it "starts the proxy with socket, allow list and log path" do
    box.run(**args)
    kw = log.first.last
    expect(log.first.first).to eq(:new)
    expect(kw).to eq(socket_path: "#{proxy_dir}/proxy.sock", allow: config.allow, log_path: "#{proxy_dir}/proxy.log")
    expect(File.directory?(proxy_dir)).to be(true)
  end

  it "starts the proxy, runs, then stops it" do
    expect(box.run(**args)).to eq(result)
    expect(log.map(&:first)).to eq(%i[new start call stop])
  end

  it "passes name, timeout and files to the container run" do
    box.run(**args)
    kw = log.find { |e| e.first == :call }.last
    expect(kw).to eq(name: "triage-1", timeout: 30, out: "/o", err: "/e")
  end

  it "builds the agent argv" do
    box.run(**args)
    argv = log.find { |e| e.first == :call }[1]
    expect(argv.first(2)).to eq(%w[podman run])
    expect(argv.each_cons(2)).to include(%w[--name triage-1], %w[--network none])
    expect(argv).to include("/h/home:/h/home:rw", "#{proxy_dir}:#{proxy_dir}:ro", "/j/env.json:/j/job/env.json:ro")
    expect(argv).to include("TRIAGE_PROXY_SOCK=#{proxy_dir}/proxy.sock", "HTTPS_PROXY=http://127.0.0.1:3128")
    expect(argv.last(2)).to eq([ "img", "agy" ])
  end

  it "sets HOME and starts above the job dir by default" do
    box.run(**args)
    argv = log.find { |e| e.first == :call }[1]
    expect(argv).to include("HOME=/h/home")
    expect(argv.each_cons(2)).to include(%w[-w /j])
  end

  it "passes the home variable and the working directory to the container" do
    box.run(**args, home_env: "CODEX_HOME", workdir: "/j/job")
    argv = log.find { |e| e.first == :call }[1]
    expect(argv).to include("CODEX_HOME=/h/home")
    expect(argv.grep(/\AHOME=/)).to be_empty
    expect(argv.each_cons(2)).to include(%w[-w /j/job])
  end

  context "when the proxy fails to start" do
    it "stops the proxy and does not run the container" do
      proxy_class.fail_start = true
      expect { box.run(**args) }.to raise_error("no socket")
      expect(log.map(&:first)).to eq(%i[new start stop])
    end
  end

  context "when the run raises" do
    let(:error) { RuntimeError.new("boom") }

    it "still stops the proxy" do
      expect { box.run(**args) }.to raise_error("boom")
      expect(log.map(&:first)).to eq(%i[new start call stop])
    end
  end

  it "supports quota mode" do
    box.run(**args.merge(mode: :quota, job_dir: nil, env_file: nil))
    expect(log.map(&:first)).to eq(%i[new start call stop])
  end

  %i[login mechanical].each do |mode|
    it "rejects #{mode} mode before starting a proxy" do
      expect { box.run(**args.merge(mode:)) }.to raise_error(ArgumentError)
      expect(log).to be_empty
    end
  end

  describe "#mechanical" do
    it "runs without a proxy" do
      expect(box.mechanical(job_dir: "/j/job", cmd: [ "pgt" ], name: "m1", timeout: 9, out: "/o", err: "/e")).to eq(result)
      expect(log.map(&:first)).to eq(%i[call])
      argv = log.first[1]
      expect(argv).to include("/j/job:/j/job:rw", "--network")
      expect(argv.last(2)).to eq([ "img", "pgt" ])
    end

    it "mounts the env file" do
      box.mechanical(job_dir: "/j/job", cmd: [ "pgt" ], name: "m1", timeout: 9, out: "/o", err: "/e", env_file: "/j/env.json")
      expect(log.first[1]).to include("/j/env.json:/j/job/env.json:ro")
    end
  end

  it "passes abort! to the container run" do
    box.abort!
    expect(fake_run.aborted).to be(true)
  end

  context "with agent_container_args" do
    let(:config) do
      base = Triage::Processor::Config.load
      values = Triage::Processor::Config::CHECKS.keys.reject { |k| k == :model }.to_h { |k| [ k, base.public_send(k) ] }
      Triage::Processor::Config.new(values.merge(agent_container_args: [ "--security-opt", "seccomp=unconfined" ]))
    end

    def argv_of(entries) = entries.find { |e| e.first == :call }[1]

    it "passes them to the agent container only, before the image" do
      box.run(**args)
      expect(argv_of(log).last(4)).to eq([ "--security-opt", "seccomp=unconfined", "img", "agy" ])
      log.clear
      box.run(**args.merge(mode: :quota, job_dir: nil, env_file: nil))
      expect(argv_of(log)).not_to include("seccomp=unconfined")
      log.clear
      box.mechanical(job_dir: "/j/job", cmd: [ "pgt" ], name: "m1", timeout: 9, out: "/o", err: "/e")
      expect(argv_of(log)).not_to include("seccomp=unconfined")
    end
  end

  it "exposes engine and root" do
    expect(box.engine).to eq("podman")
    expect(box.root).to eq(root)
  end
end
