require "rails_helper"

RSpec.describe Triage::Processor::ContainerBox, :triage_user do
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
    { cmd: [ "codex" ], home: "/h/home", name: "triage-1", timeout: 30, out: "/o", err: "/e",
      proxy_dir:, job_dir: "/j/job", env_file: "/j/env.json" }
  end

  after { FileUtils.remove_entry(root) }

  it "runs an analysis behind its proxy too, with stdin, the mirror and the agent's engine arguments" do
    box = described_class.new(config:, root:, container_run: fake_run, engine: "docker", image: "img", proxy_class:)
    expect(box.analyse(**args.except(:env_file), home_env: "CODEX_HOME", mirror: "/m/repo.git", stdin: "/j/job/README.md")).to eq(result)
    expect(log.map(&:first)).to eq(%i[new start call stop])
    _, argv, options = log[2]
    expect(options).to include(stdin: "/j/job/README.md", timeout: 30, out: "/o", err: "/e")
    expect(argv).to include("-i", "/m/repo.git:/m/repo.git:ro", "seccomp=unconfined")

    box.analyse(**args.except(:env_file), home_env: "CODEX_HOME")
    expect(log[6][1]).not_to include("-i")
    expect(log[6][2]).to include(stdin: File::NULL)
  end

  it "runs the agent container in the job dir between the start and the stop of its proxy" do
    expect(box.run(**args, home_env: "CODEX_HOME")).to eq(result)
    expect(log.map(&:first)).to eq(%i[new start call stop])
    expect(log.first.last).to eq(socket_path: "#{proxy_dir}/proxy.sock", allow: config.allow,
                                  log_path: "#{proxy_dir}/proxy.log")
    argv = log.find { |e| e.first == :call }[1]
    expect(argv.each_cons(2)).to include(%w[--name triage-1], %w[--network none], %w[-w /j/job])
    expect(argv).to include("/h/home:/h/home:rw", "#{proxy_dir}:#{proxy_dir}:ro", "CODEX_HOME=/h/home")
    expect(argv.grep(/\AHOME=/)).to be_empty
    expect(argv.last(2)).to eq([ "img", "codex" ])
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

  describe "#mechanical" do
    it "runs without a proxy, with the env file" do
      expect(box.mechanical(job_dir: "/j/job", cmd: [ "pgt" ], name: "m1", timeout: 9, out: "/o", err: "/e",
                            env_file: "/j/env.json")).to eq(result)
      expect(log.map(&:first)).to eq(%i[call])
      expect(log.first[1]).to include("/j/job:/j/job:rw", "/j/env.json:/j/job/env.json:ro", "--network")
    end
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
      expect(argv_of(log).last(4)).to eq([ "--security-opt", "seccomp=unconfined", "img", "codex" ])
      log.clear
      box.mechanical(job_dir: "/j/job", cmd: [ "pgt" ], name: "m1", timeout: 9, out: "/o", err: "/e")
      expect(argv_of(log)).not_to include("seccomp=unconfined")
    end
  end
end
