require "rails_helper"

RSpec.describe PatchCi::CiCommit do
  around do |example|
    Dir.mktmpdir { |dir| @repo_dir = File.join(dir, "repo"); example.run }
  end

  let(:fixture) { GitFixtureRepo.new(@repo_dir) }
  let(:repo) { PatchBranches::GitRepo.new(fixture.path) }
  let(:stub_file) { { described_class::STUB_PATH => "x\n" } }
  let!(:parent) { fixture.commit(subject: "patch", files: { "a.c" => "1\n", described_class::UPSTREAM_PATH => "y\n" }) }

  def patch_head = described_class.patch_head(repo, "HEAD")

  it "drops our commit, one only" do
    fixture.commit(subject: "hackorum CI for t1_1", files: stub_file)
    expect(patch_head).to eq(parent)

    below = fixture.head
    fixture.commit(subject: "hackorum CI for t1_1", files: { described_class::STUB_PATH => "z\n" })
    expect(patch_head).to eq(below)
  end

  it "keeps a commit with another subject, without the stub or with more than our paths" do
    [ [ "patch 2", stub_file ],
      [ "hackorum CI for t1_1", { described_class::UPSTREAM_PATH => "z\n" } ],
      [ "hackorum CI for t1_1", stub_file.transform_values { "2\n" }.merge("b.c" => "1\n") ] ].each do |subject, files|
      head = fixture.commit(subject: subject, files: files)
      expect(patch_head).to eq(head)
    end
  end

  it "keeps a root commit and a merge" do
    repo.run!("checkout", "--quiet", "--orphan", "root")
    repo.run!("rm", "-rfq", ".")
    root = fixture.commit(subject: "hackorum CI for t1_1", files: stub_file)
    expect(patch_head).to eq(root)

    repo.run!("merge", "--quiet", "--allow-unrelated-histories", "-m", "hackorum CI for t1_1", "master")
    expect(patch_head).to eq(repo.rev_parse("HEAD"))
  end

  it "is nil for an unknown revision" do
    expect(described_class.patch_head(repo, "nope")).to be_nil
  end

  it "sees submodules a .gitmodules wants to hide" do
    config = "[submodule \"x\"]\n\tpath = x\n\turl = https://example.invalid/x\n\tignore = all\n"
    from = fixture.commit(subject: "modules", files: { ".gitmodules" => config })
    repo.run!("update-index", "--add", "--cacheinfo", "160000,#{parent},x")
    repo.run!("commit", "--quiet", "-m", "link")

    expect(described_class.changed_paths(repo, from, "HEAD")).to eq([ "x" ])
  end
end
