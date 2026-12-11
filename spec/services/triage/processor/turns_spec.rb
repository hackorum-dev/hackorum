require "rails_helper"

RSpec.describe Triage::Processor::Turns do
  let(:dir) { Dir.mktmpdir("turns") }

  after { FileUtils.rm_rf(dir) }

  it "gives whole minutes, at least one" do
    expect([ 3600, 1500, 119, 59, 0 ].map { |s| described_class.minutes(s) }).to eq([ 60, 25, 1, 1, 1 ])
  end

  it "makes text valid UTF-8 without NUL bytes" do
    text = described_class.sanitize("a\0b\xFFc".b)
    expect(text).to be_valid_encoding
    expect(text).to eq("ab\u{fffd}c")
    expect(described_class.sanitize(nil)).to eq("")
  end

  describe ".stderr_tail" do
    it "returns the last bytes of a regular file, clean" do
      path = File.join(dir, "err.txt")
      File.binwrite(path, "START" + "m" * 6000 + "\0END")
      tail = described_class.stderr_tail(path)
      expect(tail).not_to include("START", "\0")
      expect(tail.bytesize).to eq(described_class::STDERR_TAIL_BYTES - 1)
      expect(tail).to end_with("END")
    end

    it "is empty for a missing file or a symlink" do
      target = File.join(dir, "target.txt")
      File.write(target, "secret")
      File.symlink(target, File.join(dir, "link"))
      expect(described_class.stderr_tail(File.join(dir, "none"))).to eq("")
      expect(described_class.stderr_tail(File.join(dir, "link"))).to eq("")
    end
  end

  describe ".each_event" do
    def events(text)
      path = File.join(dir, "events.jsonl")
      File.binwrite(path, text)
      [].tap { |list| described_class.each_event(path) { |e| list << e } }
    end

    it "yields the JSON objects, skipping binary, long and non-object lines" do
      stub_const("#{described_class}::MAX_LINE_BYTES", 200)
      text = "\xFF\xFE not json\n".b + "[1,2]\n" + ("x" * 300) + "\n" + %({"a":1}\n) + %({"b":"#{"y" * 300}"}\n) + %({"c":2})
      expect(events(text)).to eq([ { "a" => 1 }, { "c" => 2 } ])
    end

    it "reads nothing from a missing or linked events file" do
      File.write(File.join(dir, "real.jsonl"), %({"a":1}\n))
      File.symlink(File.join(dir, "real.jsonl"), File.join(dir, "link.jsonl"))
      [ "none", "link.jsonl" ].each do |name|
        list = []
        described_class.each_event(File.join(dir, name)) { |e| list << e }
        expect(list).to be_empty
      end
    end
  end

  describe ".hidden_paths" do
    let(:home) { File.join(File.realpath(dir), "home").tap { |h| Dir.mkdir(h) } }

    it "creates the proxy dir and answers both real paths" do
      proxy = File.join(File.realpath(dir), "ctl", "x", "proxy")
      expect(described_class.hidden_paths(Pathname(home), proxy)).to eq([ home, proxy ])
      expect(File.directory?(proxy)).to be true
    end

    it "refuses a path through a link" do
      link = File.join(File.realpath(dir), "home-link")
      File.symlink(home, link)
      expect { described_class.hidden_paths(link, File.join(dir, "proxy")) }
        .to raise_error(ArgumentError, "#{link} is not a real path")
      expect { described_class.hidden_paths(home, File.join(link, "proxy")) }.to raise_error(ArgumentError, /not a real path/)
    end
  end

  describe ".remove_entry" do
    it "removes a file, a link without its target, a directory without following links in it, and nothing" do
      target = File.join(dir, "target")
      FileUtils.mkdir_p(File.join(target, "deep"))
      File.write(File.join(target, "deep", "f"), "keep")
      File.write(File.join(dir, "file"), "x")
      File.symlink(target, File.join(dir, "link"))
      FileUtils.mkdir_p(File.join(dir, "tree", "sub"))
      File.symlink(target, File.join(dir, "tree", "sub", "out"))
      %w[file link tree none].each { |name| described_class.remove_entry(File.join(dir, name)) }
      expect(Dir.children(dir)).to eq([ "target" ])
      expect(File.read(File.join(target, "deep", "f"))).to eq("keep")
    end
  end

  describe ".restore_schema" do
    let(:paths) { Triage::Processor::Paths.new(root: dir, topic_id: "t1", run_id: "r1").create! }
    let(:job_schema) { File.join(paths.job_dir, "result.schema.json") }

    before { File.write(Triage::Processor::Unpacker.schema_copy(paths), '{"type":"object"}') }

    it "replaces a link to a file outside the job dir with a regular file, leaving the target alone" do
      target = File.join(dir, "secret.json")
      File.write(target, "secret")
      File.symlink(target, job_schema)
      described_class.restore_schema(paths)
      expect(File.lstat(job_schema)).to be_file
      expect(File.read(job_schema)).to eq('{"type":"object"}')
      expect(File.stat(job_schema).mode & 0o777).to eq(0o644 & ~File.umask)
      expect(File.read(target)).to eq("secret")
    end

    it "replaces a dangling link, a directory and a changed file, and creates a missing one" do
      File.symlink(File.join(dir, "none.json"), job_schema)
      described_class.restore_schema(paths)
      expect(File.exist?(File.join(dir, "none.json"))).to be false
      [ -> { FileUtils.mkdir_p(File.join(job_schema, "x")) }, -> { File.write(job_schema, "{}") }, -> { } ].each do |plant|
        described_class.remove_entry(job_schema)
        plant.call
        described_class.restore_schema(paths)
        expect(File.read(job_schema)).to eq('{"type":"object"}')
      end
    end

    it "raises without the control copy and leaves the job file" do
      File.write(job_schema, "{}")
      File.unlink(Triage::Processor::Unpacker.schema_copy(paths))
      expect { described_class.restore_schema(paths) }.to raise_error(Errno::ENOENT)
      expect(File.read(job_schema)).to eq("{}")
    end
  end
end
