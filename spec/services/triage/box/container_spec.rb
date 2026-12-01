require "rails_helper"

RSpec.describe Triage::Box::Container do
  let(:root) { "/srv/triage" }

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

  it "builds the fixed prefix in order" do
    argv = described_class.new(mode: :refresh, root:, image: "img", engine: "/usr/bin/podman").argv(%w[pgt refresh --only master])
    expect(argv.first(17)).to eq(%w[/usr/bin/podman run --rm --network none --security-opt label=disable --pids-limit 8192 --memory 48g --cpus 32 --shm-size 4g --userns=keep-id -v])
    expect(argv.last(5)).to eq(%w[img pgt refresh --only master])
  end

  it "takes limits from the environment and appends extra env" do
    stub_const("ENV", ENV.to_hash.merge("TRIAGE_PIDS" => "10", "TRIAGE_MEMORY" => "1g", "TRIAGE_CPUS" => "2"))
    argv = described_class.new(mode: :refresh, root:, image: "img", engine: "docker", env: { "X" => "y" }).argv(%w[true])
    expect(argv.each_cons(2)).to include(%w[--pids-limit 10], %w[--memory 1g], %w[--cpus 2], %w[-e X=y])
  end

  it "needs a job dir for mechanical mode" do
    expect { described_class.new(mode: :mechanical, root:, image: "img", engine: "podman").argv([]) }.to raise_error(ArgumentError)
  end

  it "rejects other modes" do
    expect { described_class.new(mode: :agent, root:, image: "img", engine: "podman").argv([]) }.to raise_error(ArgumentError)
  end
end
