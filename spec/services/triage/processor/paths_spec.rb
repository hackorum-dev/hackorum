require "rails_helper"

RSpec.describe Triage::Processor::Paths do
  let(:root) { Dir.mktmpdir("paths") }
  let(:paths) { described_class.new(root: root, topic_id: 12, run_id: "r-1") }

  after { FileUtils.rm_rf(root) }

  it "rejects malformed ids for both topic and run" do
    [ "x\n", "..", "", "a/b" ].each do |bad|
      expect { described_class.new(root: root, topic_id: bad, run_id: "r") }.to raise_error(ArgumentError)
      expect { described_class.new(root: root, topic_id: "1", run_id: bad) }.to raise_error(ArgumentError)
    end
  end

  it "creates both dirs with modes" do
    paths.create!
    expect(File.stat(paths.job_dir).mode & 0777).to eq(0755)
    expect(File.stat(paths.ctl_dir).mode & 0777).to eq(0700)
  end

  describe "#remove!" do
    it "deletes only the dir asked for" do
      paths.create!
      paths.remove!(ctl: false)
      expect([ File.exist?(paths.job_dir), File.exist?(paths.ctl_dir) ]).to eq([ false, true ])
      paths.create!
      paths.remove!(job: false)
      expect([ File.exist?(paths.job_dir), File.exist?(paths.ctl_dir) ]).to eq([ true, false ])
    end

    it "removes a tree with an unreadable directory" do
      paths.create!
      FileUtils.mkdir_p(File.join(paths.job_dir, "a/b"))
      File.write(File.join(paths.job_dir, "a/b/f"), "x")
      File.chmod(0, File.join(paths.job_dir, "a"))
      paths.remove!
      expect(File.exist?(paths.job_dir)).to be(false)
    end

    it "raises Error naming the paths that stay" do
      paths.create!
      parents = [ File.dirname(paths.job_dir), File.dirname(paths.ctl_dir) ]
      parents.each { |d| File.chmod(0555, d) }
      skip "root can remove anything" if Process.uid.zero?
      expect { paths.remove! }.to raise_error(described_class::Error) { |e|
        expect(e.message).to include(paths.job_dir, paths.ctl_dir)
      }
    ensure
      parents.each { |d| File.chmod(0755, d) }
    end

    it "still removes the control dir when the job dir stays" do
      paths.create!
      allow(FileUtils).to receive(:rm_rf).and_wrap_original do |m, dir, *rest|
        m.call(dir, *rest) unless dir == paths.job_dir
      end
      expect { paths.remove! }.to raise_error(described_class::Error, /#{Regexp.escape(paths.job_dir)}/)
      expect(File.exist?(paths.ctl_dir)).to be(false)
    end

    it "leaves an outside dir deep in a tree that needs the walk alone" do
      outside = Dir.mktmpdir("outside")
      File.chmod(0755, outside)
      paths.create!
      FileUtils.mkdir_p(File.join(paths.job_dir, "x/y"))
      File.symlink(outside, File.join(paths.job_dir, "x/y/ln"))
      FileUtils.mkdir_p(File.join(paths.job_dir, "x/locked/inner"))
      File.chmod(0, File.join(paths.job_dir, "x/locked"))
      paths.remove!
      expect(File.exist?(paths.job_dir)).to be(false)
      expect(File.stat(outside).mode & 0777).to eq(0755)
    ensure
      FileUtils.rm_rf(outside)
    end

    it "unlinks a symlink inside the tree and leaves its target alone" do
      outside = Dir.mktmpdir("outside")
      File.chmod(0500, outside)
      paths.create!
      File.symlink(outside, File.join(paths.job_dir, "ln"))
      paths.remove!
      expect(File.exist?(paths.job_dir)).to be(false)
      expect(File.stat(outside).mode & 0777).to eq(0500)
    ensure
      File.chmod(0700, outside)
      FileUtils.rm_rf(outside)
    end

    it "does not follow a symlinked job dir" do
      target = Dir.mktmpdir("target")
      File.write(File.join(target, "keep"), "x")
      FileUtils.mkdir_p(File.dirname(paths.job_dir))
      File.symlink(target, paths.job_dir)
      paths.remove!
      expect(File.symlink?(paths.job_dir)).to be(false)
      expect(File.read(File.join(target, "keep"))).to eq("x")
    ensure
      FileUtils.rm_rf(target)
    end
  end

  describe ".from_job_dir" do
    it "round-trips" do
      paths.create!
      back = described_class.from_job_dir(root, paths.job_dir)
      expect([ back.topic_id, back.run_id, back.job_dir ]).to eq([ "12", "r-1", paths.job_dir ])
    end

    it "round-trips for a dir that does not exist" do
      back = described_class.from_job_dir(root, paths.job_dir)
      expect(back.run_id).to eq("r-1")
    end

    it "compares real paths" do
      paths.create!
      link = "#{root}/link"
      File.symlink(root, link)
      expect(described_class.from_job_dir(link, paths.job_dir).run_id).to eq("r-1")
    end

    it "refuses dirs outside the layout" do
      expect { described_class.from_job_dir(root, "#{root}/ctl/12/r-1") }.to raise_error(ArgumentError)
      expect { described_class.from_job_dir(root, "#{root}/jobs/12") }.to raise_error(ArgumentError)
      expect { described_class.from_job_dir(root, "#{root}/jobs/12/r-1/x") }.to raise_error(ArgumentError)
      expect { described_class.from_job_dir(root, "/elsewhere/jobs/12/r-1") }.to raise_error(ArgumentError)
    end
  end
end
