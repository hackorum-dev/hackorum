require "rails_helper"

RSpec.describe Lineage::Processor::Wiring do
  around { |example| Dir.mktmpdir { |dir| @root = File.realpath(dir); example.run } }

  let(:root) { @root }
  let(:check) { instance_double(Lineage::Processor::StartCheck, call: outcome) }
  let(:outcome) { instance_double(Lineage::Processor::StartCheck::Result, ok?: true) }

  before { allow(Lineage::Processor::StartCheck).to receive(:at).and_return(check) }

  # an engine that has the image or not
  def engine(status = 0)
    File.join(root, "podman#{status}").tap do |path|
      File.write(path, "#!/bin/sh\nexit #{status}\n")
      File.chmod(0o755, path)
    end
  end

  def wiring(kind, **options) = described_class.new(kind, **{ root:, engine: engine }.merge(options))

  def log_in
    FileUtils.mkdir_p(File.join(root, "codex-home"))
    File.write(File.join(root, "codex-home", "auth.json"), JSON.generate(tokens: { access_token: "a" * 30 }))
  end

  it "says which task brings what is missing" do
    expect { wiring("lineage", engine: engine(1)).ready! }.to raise_error(described_class::NotReady, /run task triage-image/)
    expect { wiring("lineage", engine: "/no/podman").ready! }.to raise_error(described_class::NotReady, /does not run/)
    expect { wiring("lineage").ready! }.to raise_error(described_class::NotReady, /run task triage-refresh/)
    expect { wiring("classify").ready! }
      .to raise_error(described_class::NotReady, "codex login auth.json is missing, run: TRIAGE_RUNNER=codex task triage-login")
    expect(check).not_to have_received(:call)
  end

  it "checks the sandbox, whatever processor.yml says" do
    log_in
    wiring("classify").ready!
    expect(check).to have_received(:call).once

    allow(outcome).to receive_messages(ok?: false, problem: "sandbox:token=visible")
    allow(Triage::Processor::Config).to receive(:load)
      .and_wrap_original { |load, *args, **kw| load.call(*args, **kw).dup.tap { |c| allow(c).to receive(:sandbox_preflight).and_return(false) } }
    expect { wiring("classify").ready! }.to raise_error(described_class::NotReady, /sandbox:token=visible/)
  end

  it "always runs codex, with job dirs apart from those of triage" do
    ENV["TRIAGE_RUNNER"] = "claude"
    lineage = wiring("lineage")
    expect(lineage.config.runner).to eq("codex")
    expect(lineage.paths(3, 7)).to have_attributes(job_dir: "#{root}/lineage/jobs/3/7", ctl_dir: "#{root}/lineage/ctl/3/7")
    expect(lineage.mirror).to eq("#{root}/repo.git")
    expect(lineage.completer).to be_a(Lineage::BundleCompleter)
    expect(wiring("classify")).to have_attributes(mirror: nil, completer: Classify::NoopCompleter)
  end
end
