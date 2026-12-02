require "rails_helper"
require "tmpdir"

RSpec.describe Triage::Box do
  def sh(*cmd)
    out = IO.popen(cmd, err: [ :child, :out ], &:read)
    raise out unless $?.success?
  end

  def upstream_in(dir)
    path = "#{dir}/up"
    sh("git", "init", "-q", path)
    sh("git", "-C", path, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x")
    path
  end

  let(:spawned) { [] }
  let(:spawn) { ->(argv) { spawned << argv; 0 } }

  describe ".refresh!" do
    it "refuses with a parked job, touching nothing" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p("#{root}/jobs/1/2")
        FileUtils.touch("#{root}/jobs/1/2/parked")
        expect { described_class.refresh!(%w[--only master], spawn:, root:) }.to raise_error(Triage::Box::Parked, /#{root}\/jobs\/1\/2/)
        expect(spawned).to be_empty
        expect(File.exist?("#{root}/repo.git")).to be(false)
      end
    end

    it "rechecks parked jobs once the lock is held" do
      Dir.mktmpdir do |tmp|
        root = "#{tmp}/root"
        FileUtils.mkdir_p("#{root}/jobs/1/2")
        allow(Triage::Box::Lock).to receive(:hold).and_wrap_original do |orig, r, &blk|
          orig.call(r) do
            FileUtils.touch("#{root}/jobs/1/2/parked")
            blk.call
          end
        end
        expect { described_class.refresh!([], spawn:, root:, upstream: "#{tmp}/nope") }.to raise_error(Triage::Box::Parked)
        expect(spawned).to be_empty
        expect(File.exist?("#{root}/repo.git")).to be(false)
      end
    end

    it "raises Busy while the lock is held" do
      Dir.mktmpdir do |root|
        Triage::Box::Lock.hold(root) do
          expect { described_class.refresh!([], spawn:, root:) }.to raise_error(Triage::Box::Lock::Busy)
        end
        expect(spawned).to be_empty
      end
    end

    it "clones, lays out the root, spawns, then fetches next time" do
      Dir.mktmpdir do |tmp|
        root = "#{tmp}/root"
        up = upstream_in(tmp)
        status = nil
        expect { status = described_class.refresh!(%w[--only master], spawn:, root:, upstream: up) }
          .to output("cloning #{up} into #{File.realpath(tmp)}/root/repo.git ...\n").to_stderr
        expect(status).to eq(0)
        %w[src build inst ccache jobs repo.git].each { |d| expect(File.directory?("#{root}/#{d}")).to be(true) }
        expect(File.symlink?("#{root}/builds.json")).to be(true)
        expect(File.readlink("#{root}/builds.json")).to eq("inst/builds.json")
        expect(spawned.size).to eq(1)
        expect(spawned.first.last(4)).to eq(%w[pgt refresh --only master])
        expect(spawned.first.each_cons(2)).to include(%w[--network none])

        sh("git", "-C", up, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "y")
        expect { described_class.refresh!([], spawn:, root:, upstream: "/nonexistent") }.not_to output.to_stderr
        expect(spawned.size).to eq(2)
        head = IO.popen([ "git", "-C", "#{root}/repo.git", "rev-list", "--count", "HEAD" ], &:read).to_i
        expect(head).to eq(2)
      end
    end

    it "raises with git output when git fails" do
      Dir.mktmpdir do |tmp|
        expect {
          expect { described_class.refresh!([], spawn:, root: "#{tmp}/root", upstream: "#{tmp}/nope") }.to raise_error(RuntimeError, /nope/)
        }.to output(/cloning/).to_stderr
        expect(spawned).to be_empty
      end
    end
  end

  describe ".mechanical!" do
    it "rejects a dir outside jobs and a missing one" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p("#{root}/other/1/2")
        expect { described_class.mechanical!("#{root}/other/1/2", %w[true], spawn:, root:) }.to raise_error(ArgumentError)
        expect { described_class.mechanical!("#{root}/jobs/1/2", %w[true], spawn:, root:) }.to raise_error(ArgumentError)
        FileUtils.mkdir_p("#{root}/jobs/1")
        expect { described_class.mechanical!("#{root}/jobs/1", %w[true], spawn:, root:) }.to raise_error(ArgumentError)
        expect(spawned).to be_empty
      end
    end

    it "rejects symlinked and dotdot job dirs that leave the jobs tree" do
      Dir.mktmpdir do |tmp|
        root = File.realpath(tmp)
        FileUtils.mkdir_p([ "#{root}/outside/2", "#{root}/jobs/1" ])
        File.symlink("#{root}/outside/2", "#{root}/jobs/1/2")
        File.symlink("#{root}/outside", "#{root}/jobs/3")
        FileUtils.mkdir_p("#{root}/jobs/5/6")
        [ "#{root}/jobs/1/2", "#{root}/jobs/3/2", "#{root}/jobs/1/..", "#{root}/jobs/5/6/../..", "#{root}/jobs/5/6/../../.." ].each do |dir|
          expect { described_class.mechanical!(dir, %w[true], spawn:, root:) }.to raise_error(ArgumentError), dir
        end
        expect(spawned).to be_empty
      end
    end

    it "uses the resolved root everywhere when the root is a symlink" do
      Dir.mktmpdir do |tmp|
        real = File.realpath(tmp)
        FileUtils.mkdir_p("#{real}/real/jobs/1/2")
        File.symlink("#{real}/real", "#{real}/link")
        described_class.mechanical!("#{real}/link/jobs/1/2", %w[pgt matrix], spawn:, root: "#{real}/link")
        argv = spawned.first
        expect(argv).to include("PGT_ROOT=#{real}/real", "PGT_JOB=#{real}/real/jobs/1/2", "#{real}/real/inst:#{real}/real/inst:ro", "#{real}/real/jobs/1/2:#{real}/real/jobs/1/2:rw")
        expect(argv.grep(/link/)).to be_empty
      end
    end

    it "spawns the mechanical container for a job dir" do
      Dir.mktmpdir do |root|
        root = File.realpath(root)
        FileUtils.mkdir_p("#{root}/jobs/1/2")
        expect(described_class.mechanical!("#{root}/jobs/1/2", %w[pgt matrix], spawn:, root:)).to eq(0)
        expect(spawned.first).to include("#{root}/jobs/1/2:#{root}/jobs/1/2:rw")
        expect(spawned.first.last(2)).to eq(%w[pgt matrix])
      end
    end
  end

  describe ".agy_binary" do
    def exe(dir, name = "agy")
      path = File.join(dir, name)
      File.write(path, "#!/bin/sh\n")
      File.chmod(0o755, path)
      path
    end

    it "prefers TRIAGE_AGY_BIN" do
      Dir.mktmpdir do |dir|
        bin = exe(dir, "mine")
        stub_const("ENV", ENV.to_hash.merge("TRIAGE_AGY_BIN" => bin, "PATH" => dir))
        expect(described_class.agy_binary).to eq(bin)
      end
    end

    it "ignores a non-executable TRIAGE_AGY_BIN" do
      Dir.mktmpdir do |dir|
        File.write("#{dir}/mine", "x")
        stub_const("ENV", ENV.to_hash.merge("TRIAGE_AGY_BIN" => "#{dir}/mine", "PATH" => dir))
        expect(described_class.agy_binary).to be_nil
      end
    end

    it "takes the first executable agy on PATH" do
      Dir.mktmpdir do |one|
        Dir.mktmpdir do |two|
          File.write("#{one}/agy", "x")
          bin = exe(two)
          stub_const("ENV", ENV.to_hash.except("TRIAGE_AGY_BIN").merge("PATH" => [ one, two ].join(":")))
          expect(described_class.agy_binary).to eq(bin)
        end
      end
    end

    it "skips empty PATH entries" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          exe(dir)
          stub_const("ENV", ENV.to_hash.except("TRIAGE_AGY_BIN").merge("PATH" => ":"))
          expect(described_class.agy_binary).to be_nil
        end
      end
    end

    it "returns nil when there is none" do
      Dir.mktmpdir do |dir|
        stub_const("ENV", ENV.to_hash.except("TRIAGE_AGY_BIN").merge("PATH" => dir))
        expect(described_class.agy_binary).to be_nil
      end
    end
  end

  describe "image inputs" do
    def env(extra)
      stub_const("ENV", ENV.to_hash.except("TRIAGE_AGY_BIN", "TRIAGE_CODEX_VERSION", "TRIAGE_CLAUDE_VERSION", "TRIAGE_RUNNER").merge(extra))
    end

    describe ".build_image" do
      let(:spawned) { [] }
      let(:spawn) { ->(argv) { spawned << argv; 0 } }

      def context(dir)
        ctx = "#{dir}/ctx"
        FileUtils.mkdir_p("#{ctx}/agy-src")
        FileUtils.touch("#{ctx}/agy-src/.keep")
        File.write("#{ctx}/Containerfile", "")
        ctx
      end

      def agy(dir)
        FileUtils.mkdir_p("#{dir}/abin")
        File.write("#{dir}/abin/agy", "#!/bin/sh\necho 'agy 1.2.3'\n")
        File.chmod(0o755, "#{dir}/abin/agy")
        "#{dir}/abin"
      end

      it "stages agy from the host and leaves codex to the Containerfile" do
        Dir.mktmpdir do |dir|
          ctx = context(dir)
          out = StringIO.new
          env("ENGINE" => "podman", "PATH" => agy(dir))
          expect(described_class.build_image(spawn, context: ctx, out:)).to eq(0)
          expect(spawned.first).to eq([ "podman", "build", "--build-arg", "AGY_VERSION=agy1.2.3", "-t", "hackorum-triage",
                                        "-f", "#{ctx}/Containerfile", ctx ])
          expect(File.executable?("#{ctx}/agy-src/agy")).to be(true)
          expect(out.string).to eq("agy: #{dir}/abin/agy\ncodex: npm @openai/codex@<the Containerfile's CODEX_VERSION>\n" \
                                     "claude: npm @anthropic-ai/claude-code@<the Containerfile's CLAUDE_VERSION>\n")
        end
      end

      it "passes TRIAGE_CODEX_VERSION and refuses one that is not a version" do
        Dir.mktmpdir do |dir|
          ctx = context(dir)
          env("ENGINE" => "podman", "PATH" => "", "TRIAGE_CODEX_VERSION" => "0.173.1")
          described_class.build_image(spawn, context: ctx, out: StringIO.new)
          expect(spawned.first).to eq([ "podman", "build", "--build-arg", "CODEX_VERSION=0.173.1", "-t", "hackorum-triage",
                                        "-f", "#{ctx}/Containerfile", ctx ])
          env("ENGINE" => "podman", "PATH" => "", "TRIAGE_CODEX_VERSION" => "1; rm -rf /")
          expect { described_class.build_image(spawn, context: ctx, out: StringIO.new) }
            .to raise_error(ArgumentError, /TRIAGE_CODEX_VERSION is not a version/)
          expect(spawned.size).to eq(1)
        end
      end

      it "passes TRIAGE_CLAUDE_VERSION and refuses one that is not a version" do
        Dir.mktmpdir do |dir|
          ctx = context(dir)
          out = StringIO.new
          env("ENGINE" => "podman", "PATH" => "", "TRIAGE_CLAUDE_VERSION" => "2.1.400")
          described_class.build_image(spawn, context: ctx, out:)
          expect(spawned.first).to eq([ "podman", "build", "--build-arg", "CLAUDE_VERSION=2.1.400", "-t", "hackorum-triage",
                                        "-f", "#{ctx}/Containerfile", ctx ])
          expect(out.string).to end_with("claude: npm @anthropic-ai/claude-code@2.1.400\n")
          env("ENGINE" => "podman", "PATH" => "", "TRIAGE_CLAUDE_VERSION" => "1.0; rm")
          expect { described_class.build_image(spawn, context: ctx, out: StringIO.new) }
            .to raise_error(ArgumentError, /TRIAGE_CLAUDE_VERSION is not a version/)
          expect(spawned.size).to eq(1)
        end
      end

      it "builds without agy for the codex runner and clears a stale agy" do
        Dir.mktmpdir do |dir|
          ctx = context(dir)
          File.write("#{ctx}/agy-src/agy", "old")
          env("ENGINE" => "podman", "PATH" => "", "TRIAGE_RUNNER" => "codex")
          described_class.build_image(spawn, context: ctx, out: StringIO.new)
          expect(spawned.first.join(" ")).not_to include("AGY_VERSION")
          expect(Dir.children("#{ctx}/agy-src")).to eq([ ".keep" ])
        end
      end

      it "refuses to build without agy when agy is the configured runner" do
        Dir.mktmpdir do |dir|
          env("ENGINE" => "podman", "PATH" => "", "TRIAGE_RUNNER" => "agy")
          expect { described_class.build_image(spawn, context: context(dir), out: StringIO.new) }
            .to raise_error(ArgumentError, /configured runner is agy, but agy was not found/)
          expect(spawned).to be_empty
        end
      end

      it "removes a legacy triage/agy file and a staged codex dir of an older build" do
        Dir.mktmpdir do |dir|
          ctx = context(dir)
          File.write("#{ctx}/agy", "old")
          FileUtils.mkdir_p("#{ctx}/codex/bin")
          env("ENGINE" => "podman", "PATH" => "")
          described_class.build_image(spawn, context: ctx, out: StringIO.new)
          expect(File.exist?("#{ctx}/agy")).to be(false)
          expect(File.exist?("#{ctx}/codex")).to be(false)
        end
      end

      it "reads the runner from the processor config when TRIAGE_RUNNER is not set" do
        Dir.mktmpdir do |dir|
          env({})
          File.write("#{dir}/p.yml", "runner: agy\n")
          expect(described_class.configured_runner("#{dir}/p.yml")).to eq("agy")
          File.write("#{dir}/p.yml", "- not a map\n")
          expect(described_class.configured_runner("#{dir}/p.yml")).to eq("codex")
          expect(described_class.configured_runner("#{dir}/missing.yml")).to eq("codex")
        end
      end
    end

    it "the Containerfile installs claude code from npm at a pinned version, with socat" do
      text = Rails.root.join("triage/Containerfile").read
      expect(text[/apt-get install.*?rm -rf/m]).to match(/\ssocat\s/)
      expect(text).to include("ARG CLAUDE_VERSION=2.1.334")
      expect(text).to include('"@anthropic-ai/claude-code@${CLAUDE_VERSION}"')
      expect(text).to include("/opt/triage/claude.version")
    end

    it "the Containerfile installs codex from npm at a pinned version, with bubblewrap and ripgrep" do
      text = Rails.root.join("triage/Containerfile").read
      apt = text[/apt-get install.*?rm -rf/m]
      expect(apt).to match(/\sbubblewrap\s/).and match(/\sripgrep\s/).and match(/\snodejs npm\s/)
      expect(text).to include("ARG CODEX_VERSION=0.172.0")
      expect(text).to include('npm install -g --no-fund --no-audit "@openai/codex@${CODEX_VERSION}"')
      expect(text).to include("codex --version > /opt/triage/codex.version")
    end
  end
end
