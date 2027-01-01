require "rails_helper"

RSpec.describe Lineage::Processor::StartCheck do
  around { |example| Dir.mktmpdir { |dir| @root = File.realpath(dir); example.run } }

  let(:root) { @root }
  let(:version) { described_class::TOOLS.fetch("versions").first }
  let(:wiring) { Lineage::Processor::Wiring.new("lineage", root:, engine: "podman") }
  let(:closed) { { token: "hidden", socket: "hidden", proc: "hidden", environ: "hidden", network: "blocked", tmp: "ok", git: "ok" } }
  let(:open) do
    { token: "visible", socket: "visible", proc: "visible", environ: "visible", network: "open", tmp: "ok", git: "ok",
      env: "ok", codex: version }
  end

  before do
    FileUtils.mkdir_p(File.join(root, "codex-home"))
    File.write(File.join(root, "codex-home", "auth.json"), JSON.generate(tokens: { access_token: "a" * 30 }))
  end

  def check(*facts, on: wiring)
    @box = TriageFakes::Box.new(*facts.map do |list|
      ->(kw) { File.write(File.join(kw[:job_dir], "check.out"), list.map { |k, v| "#{k}=#{v}\n" }.join); { err: "bwrap: no\n" } }
    end)
    described_class.at(wiring: on, box: @box, say: ->(_) { }).call
  end

  it "holds when the sandbox hides what the container shows, and leaves no dirs" do
    expect(check(closed, open)).to be_ok
    inside, outside = @box.calls
    expect(inside[:cmd]).to include("codex", "sandbox", *Triage::CodexRunner.sandbox_options(wiring.home.path, inside[:proxy_dir]))
    expect(outside[:cmd]).not_to include("codex")
    expect(@box.calls).to all(include(mirror: "#{root}/repo.git", home_env: "CODEX_HOME"))
    expect(Dir.glob("#{root}/lineage/*/check/*")).to be_empty
  end

  it "names every point that is different" do
    closed.each_key do |key|
      result = check(closed.merge(key => "bad"), open)
      expect(result).not_to be_ok
      expect(result.problem).to eq("sandbox:#{key}=bad; bwrap: no")
    end
    open.except(:tmp).each_key { |key| expect(check(closed, open.merge(key => "bad")).failing).to eq([ "container:#{key}=bad" ]) }
  end

  it "does not hold without facts or when the container does not start" do
    expect(check([], []).failing).to include("sandbox:token=missing", "container:token=missing")
    expect(check(->(_) { }).problem).to be_present
  end

  it "asks for the mirror only for jobs that have it" do
    classify = Lineage::Processor::Wiring.new("classify", root:, engine: "podman")
    expect(check(closed.except(:git), open.except(:git), on: classify)).to be_ok
  end

  # a codex that runs the command without any sandbox
  it "sees with the real script that a sandbox is missing" do
    bin = SandboxScriptStub.bin(root, curl: "405")
    %w[sh bash sleep mktemp grep git].each { |tool| File.symlink(SandboxScriptStub.which(tool), File.join(bin, tool)) }
    SandboxScriptStub.executable(File.join(bin, "codex"), <<~SH)
      #!/bin/sh
      if [ "$1" = --version ]; then echo "codex-cli #{version}"; exit; fi
      while [ "$1" != -- ]; do shift; done
      shift
      exec "$@"
    SH
    GitFixtureRepo.new(File.join(root, "src")).commit(subject: "x")
    system("git", "clone", "-q", "--mirror", File.join(root, "src"), File.join(root, "repo.git"), exception: true)
    run = lambda do |kw|
      File.write(File.join(kw[:proxy_dir], "proxy.sock"), "")
      pid = Process.spawn({ "PATH" => bin, "HOME" => "/", "LANG" => "C.UTF-8", "EXTRA" => "1" }, *kw[:cmd], chdir: kw[:job_dir], pgroup: true,
                          unsetenv_others: true, out: kw[:out], err: kw[:err])
      Process.wait(pid)
      Process.kill("KILL", -pid)
      {}
    end

    result = described_class.at(wiring:, box: TriageFakes::Box.new(run, run), say: ->(_) { }).call

    expect(result.failing).to eq(
      %w[sandbox:token=visible sandbox:socket=visible sandbox:proc=visible sandbox:environ=visible sandbox:network=open] +
      [ 'container:env=["EXTRA"]' ]
    )
  end
end
