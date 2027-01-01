require "rails_helper"

RSpec.describe Triage::Box::Container, :triage_user do
  around do |example|
    Dir.mktmpdir("triage") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  let(:root) { @root }

  it "mounts a private passwd file read-only for Docker" do
    argv = described_class.new(mode: :mechanical, root:, job_dir: "#{root}/jobs/1/2", image: "img", engine: "/usr/bin/docker").argv([])
    passwd = "#{root}/passwd-#{Process.uid}-#{Process.gid}"
    expect(argv.each_cons(2)).to include([ "-v", "#{passwd}:/etc/passwd:ro" ])
    expect(File.readlines(passwd, chomp: true)).to include("triage:x:#{Process.uid}:#{Process.gid}:triage:/tmp:/bin/sh")
  end

  it "runs AddressSanitizer with a named user in the triage image" do
    image = ENV["TRIAGE_TEST_IMAGE"] || skip("set TRIAGE_TEST_IMAGE to run the image test")
    %w[repo.git src build inst job].each { |dir| Dir.mkdir("#{root}/#{dir}") }
    container = described_class.new(mode: :mechanical, root:, job_dir: "#{root}/job", image:, engine: ENV.fetch("ENGINE", "docker"))
    script = <<~SH
      id -un
      test ! -w /etc/passwd
      echo 'int main(void) { return 0; }' > a.c
      gcc -fsanitize=address a.c -o a
      ASAN_OPTIONS=detect_leaks=0 ./a
    SH
    expect(system(*container.argv([ "sh", "-ec", script ]))).to be(true)
  end

  it "runs mechanical jobs without network, read-only except the job dir" do
    argv = described_class.new(mode: :mechanical, root:, job_dir: "#{root}/jobs/1/2", image: "img", engine: "podman").argv(%w[pgt matrix])
    expect(argv.first(3)).to eq(%w[podman run --rm])
    expect(argv.each_cons(2)).to include(%w[--network none])
    expect(argv).to include("#{root}/inst:#{root}/inst:ro", "#{root}/jobs/1/2:#{root}/jobs/1/2:rw", "--userns=keep-id")
    expect(argv.grep(/ccache:/)).to be_empty
    expect(argv).to include("PGT_ROOT=#{root}", "PGT_CCACHE=off", "PGT_ROLE=orchestrator", "PGT_JOB=#{root}/jobs/1/2")
    expect(argv.each_cons(2)).to include([ "-w", "#{root}/jobs/1/2" ])
    expect(argv.last(3)).to eq(%w[img pgt matrix])
    expect(argv.grep(/:rw\z/).size).to eq(1)
  end

  it "lets refresh write builds and ccache, not repo.git" do
    argv = described_class.new(mode: :refresh, root:, image: "img", engine: "docker").argv(%w[pgt refresh])
    expect(argv).to include("#{root}/repo.git:#{root}/repo.git:ro", "#{root}/inst:#{root}/inst:rw", "#{root}/ccache:#{root}/ccache:rw", "PGT_CCACHE=rw")
    expect(argv).not_to include("--userns=keep-id")
    expect(argv.each_cons(2)).to include([ "--user", "#{Process.uid}:#{Process.gid}" ])
    expect(argv.grep(/PGT_JOB/)).to be_empty
    expect(argv).not_to include("-w")
  end

  it "takes limits from the environment and appends extra env" do
    stub_const("ENV", ENV.to_hash.merge("TRIAGE_PIDS" => "10", "TRIAGE_MEMORY" => "1g", "TRIAGE_CPUS" => "2"))
    argv = described_class.new(mode: :refresh, root:, image: "img", engine: "docker", env: { "X" => "y" }).argv(%w[true])
    expect(argv.each_cons(2)).to include(%w[--pids-limit 10], %w[--memory 1g], %w[--cpus 2], %w[-e X=y])
  end

  it "needs a job dir for mechanical mode" do
    expect { described_class.new(mode: :mechanical, root:, image: "img", engine: "podman").argv([]) }.to raise_error(ArgumentError)
  end

  describe "agent and login modes" do
    let(:job) { "#{root}/jobs/1/2" }
    let(:home) { "#{root}/codex-home" }
    let(:proxy) { "#{root}/jobs/1/proxy" }
    let(:env_file) { "#{root}/jobs/1/env.json" }
    let(:proxy_env) do
      %w[HTTPS_PROXY HTTP_PROXY https_proxy http_proxy].map { |k| "#{k}=http://127.0.0.1:3128" } +
        [ "NO_PROXY=127.0.0.1,localhost", "no_proxy=127.0.0.1,localhost" ]
    end

    def build(mode, **opts)
      described_class.new(mode:, root:, image: "img", **{ engine: "podman" }.merge(opts))
    end

    def mounts(argv)
      argv.each_cons(2).select { |a, _| a == "-v" }.map(&:last)
    end

    def envs(argv)
      argv.each_cons(2).select { |a, _| a == "-e" }.map(&:last)
    end

    %i[agent analysis mechanical].each do |mode|
      it "drops all capabilities and prevents new privileges for #{mode}" do
        argv = build(mode, job_dir: job, home:, proxy_dir: proxy, env_file:).argv([]).take_while { |arg| arg != "img" }
        expect(argv.each_cons(2)).to include(%w[--security-opt no-new-privileges], %w[--cap-drop ALL])
      end

      it "refuses to launch #{mode} as root" do
        allow(Process).to receive(:uid).and_return(0)
        expect { build(mode, job_dir: job, home:, proxy_dir: proxy, env_file:).argv([]) }.to raise_error(ArgumentError, /root/)
      end
    end

    it "runs the agent offline in the job dir with writable job dir and home" do
      argv = build(:agent, job_dir: job, home:, proxy_dir: proxy, env_file:).argv(%w[codex])
      expect(argv.each_cons(2)).to include(%w[--network none], [ "-w", job ])
      expect(mounts(argv)).to eq(
        %W[#{root}/repo.git:#{root}/repo.git:ro #{root}/src:#{root}/src:ro #{root}/build:#{root}/build:ro #{root}/inst:#{root}/inst:ro
           #{job}:#{job}:rw #{home}:#{home}:rw #{proxy}:#{proxy}:ro #{env_file}:#{job}/env.json:ro]
      )
      expect(envs(argv)).to match_array(
        %W[PGT_ROOT=#{root} PGT_JOB=#{job} PGT_ROLE=agent PGT_CCACHE=off HOME=#{home} TRIAGE_PROXY_SOCK=#{proxy}/proxy.sock] + proxy_env
      )
      expect(argv.last(2)).to eq(%w[img codex])
    end

    it "gives an analysis its job dir, home, proxy and mirror, and nothing of the host" do
      passwd = "#{root}/passwd-#{Process.uid}-#{Process.gid}:/etc/passwd:ro"
      options = { job_dir: job, home:, proxy_dir: proxy, home_env: "CODEX_HOME", stdin: true }
      argv = build(:analysis, mirror: "#{root}/repo.git", **options).argv(%w[codex])
      expect(mounts(argv)).to match_array(
        [ passwd, "#{job}:#{job}:rw", "#{home}:#{home}:rw", "#{proxy}:#{proxy}:ro", "#{root}/repo.git:#{root}/repo.git:ro" ]
      )
      expect(envs(argv)).to match_array([ "CODEX_HOME=#{home}", "TRIAGE_PROXY_SOCK=#{proxy}/proxy.sock" ] + proxy_env)
      expect(argv.each_cons(2)).to include(%w[--network none], %w[--security-opt no-new-privileges], %w[--cap-drop ALL], [ "-w", job ])
      expect(argv).to include("-i", "--pull=never", "--userns=keep-id", "--http-proxy=false", "--passwd=false", "--no-hosts")

      argv = build(:analysis, engine: "docker", **options).argv(%w[codex])
      expect(mounts(argv)).to match_array([ passwd, "#{job}:#{job}:rw", "#{home}:#{home}:rw", "#{proxy}:#{proxy}:ro" ])
      expect(argv).to include("--pull=never", "#{Process.uid}:#{Process.gid}")
      expect(argv.grep(/http-proxy|no-hosts|--passwd/)).to be_empty
    end

    it "points another variable at the home and leaves HOME to the image" do
      argv = build(:agent, job_dir: job, home:, proxy_dir: proxy, env_file:, home_env: "CODEX_HOME").argv(%w[codex])
      expect(envs(argv)).to include("CODEX_HOME=#{home}")
      expect(envs(argv).grep(/\AHOME=/)).to be_empty
      expect(mounts(argv)).to include("#{home}:#{home}:rw")
      expect(envs(build(:login, home:, home_env: "CODEX_HOME").argv([]))).to eq([ "CODEX_HOME=#{home}" ])
    end

    it "rejects a home variable that is not a home" do
      [ "CLAUDE_CONFIG", "PGT_ROOT", "home", "HOME\nX", "XHOME", "", nil ].each do |bad|
        expect { build(:agent, job_dir: job, home:, proxy_dir: proxy, env_file:, home_env: bad).argv([]) }
          .to raise_error(ArgumentError, /home variable/), bad.inspect
      end
    end

    it "puts extra args after the fixed arguments and before the image" do
      extra = [ "--security-opt", "seccomp=unconfined" ]
      argv = build(:agent, job_dir: job, home:, proxy_dir: proxy, env_file:, extra_args: extra).argv(%w[codex exec x])
      expect(argv.last(6)).to eq(%w[--security-opt seccomp=unconfined img codex exec x])
      expect(argv.index("seccomp=unconfined")).to be > argv.rindex("-e")
    end

    it "rejects extra args that are not strings or hold a newline" do
      [ [ "a\nb" ], [ 1 ], "--x" ].each do |extra|
        expect { build(:agent, job_dir: job, home:, proxy_dir: proxy, env_file:, extra_args: extra).argv([]) }
          .to raise_error(ArgumentError, /extra args/), extra.inspect
      end
    end

    it "needs all paths for the agent" do
      full = { job_dir: job, home:, proxy_dir: proxy, env_file: }
      full.each_key do |key|
        expect { build(:agent, **full.except(key)).argv([]) }.to raise_error(ArgumentError, /#{key}/)
      end
    end

    it "runs login interactive with network" do
      argv = build(:login, home:).argv(%w[codex login])
      expect(argv).not_to include("--network")
      expect(argv).to include("-it")
      expect(argv.each_cons(2)).to include([ "-w", home ], [ "--pids-limit", "8192" ])
      expect(mounts(argv)).to eq([ "#{home}:#{home}:rw" ])
      expect(envs(argv)).to eq([ "HOME=#{home}" ])
      expect { build(:login).argv([]) }.to raise_error(ArgumentError)
    end

    it "adds the env file to mechanical after the job dir" do
      argv = build(:mechanical, job_dir: job, env_file:).argv(%w[pgt matrix])
      expect(mounts(argv).last(2)).to eq([ "#{job}:#{job}:rw", "#{env_file}:#{job}/env.json:ro" ])
      plain = build(:mechanical, job_dir: job).argv(%w[pgt matrix])
      expect(mounts(plain).size).to eq(5)
    end

    it "names the container right after run --rm" do
      argv = build(:refresh, name: "triage-1.x_y").argv([])
      expect(argv.first(5)).to eq(%w[podman run --rm --name triage-1.x_y])
      expect(build(:refresh).argv([])).not_to include("--name")
    end

    it "rejects bad names" do
      [ "", "-x", "a b", "a:b", ".a", "a\n" ].each do |name|
        expect { build(:refresh, name:).argv([]) }.to raise_error(ArgumentError), name.inspect
      end
    end

    it "rejects paths that break the mount syntax" do
      [ "#{home}:x", "#{home}\nx" ].each do |bad|
        expect { build(:login, home: bad).argv([]) }.to raise_error(ArgumentError)
        expect { build(:agent, job_dir: job, home:, proxy_dir: bad, env_file:).argv([]) }.to raise_error(ArgumentError)
        expect { build(:agent, job_dir: bad, home:, proxy_dir: proxy, env_file:).argv([]) }.to raise_error(ArgumentError)
        expect { build(:agent, job_dir: job, home:, proxy_dir: proxy, env_file: bad).argv([]) }.to raise_error(ArgumentError)
      end
    end

    it "checks root and accepts pathnames" do
      expect { described_class.new(mode: :login, root: "/a:b", image: "img", engine: "podman", home:).argv([]) }.to raise_error(ArgumentError)
      argv = build(:login, home: Pathname.new(home)).argv([])
      expect(mounts(argv)).to eq([ "#{home}:#{home}:rw" ])
      expect { build(:login, home: Pathname.new("#{home}:x")).argv([]) }.to raise_error(ArgumentError)
    end

    it "rejects colliding mount sources" do
      expect { build(:agent, job_dir: job, home: job, proxy_dir: proxy, env_file:).argv([]) }.to raise_error(ArgumentError, /distinct/)
      expect { build(:agent, job_dir: job, home:, proxy_dir: proxy, env_file: proxy).argv([]) }.to raise_error(ArgumentError, /distinct/)
      expect { build(:agent, job_dir: job, home: "#{root}/inst", proxy_dir: proxy, env_file:).argv([]) }
        .to raise_error(ArgumentError, /distinct/)
    end

    it "lets the caller env override" do
      argv = build(:login, home:, env: { "HOME" => "/x", "A" => "b" }).argv([])
      expect(envs(argv)).to eq(%w[HOME=/x A=b])
    end
  end
end
