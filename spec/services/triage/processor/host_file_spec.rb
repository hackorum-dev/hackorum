require "rails_helper"

RSpec.describe Triage::Processor::HostFile do
  let(:dir) { Dir.mktmpdir("hostfile") }
  let(:path) { File.join(dir, "data") }

  after { FileUtils.rm_rf(dir) }

  describe ".read" do
    def read(**opts) = described_class.read(path, cap: 8, **opts)

    it "reads a regular file up to the cap, its tail, its text or its JSON" do
      File.binwrite(path, "12345678")
      expect(read).to eq("12345678")
      expect(read.encoding).to eq(Encoding::BINARY)
      File.binwrite(path, "0123456789")
      expect(read(tail: true)).to eq("23456789")
      File.write(path, %({"a":1}))
      expect([ read(utf8: true), read(json: true) ]).to eq([ %({"a":1}), { "a" => 1 } ])
    end

    it "refuses a missing file, a link, a FIFO, a directory, one over the cap, bad UTF-8 and bad JSON" do
      expect { read }.to raise_error(described_class::Missing, "is missing")
      File.write(File.join(dir, "target"), "x")
      File.symlink(File.join(dir, "target"), path)
      expect { read }.to raise_error(described_class::Error, "is not a regular file")
      File.unlink(path)
      File.mkfifo(path)
      expect { read }.to raise_error(described_class::Error, "is not a regular file")
      File.unlink(path)
      Dir.mkdir(path)
      expect { read }.to raise_error(described_class::Error, "is not a regular file")
      Dir.rmdir(path)
      File.binwrite(path, "123456789")
      expect { read }.to raise_error(described_class::Error, "is too large")
      File.binwrite(path, "\xFFx")
      expect { read(utf8: true) }.to raise_error(described_class::Error, "is not valid UTF-8")
      File.binwrite(path, "{x")
      expect { read(json: true) }.to raise_error(described_class::Error, "is not valid JSON")
    end
  end

  describe ".write" do
    it "replaces the file with its mode and leaves no temp file" do
      File.write(path, "old")
      expect(described_class.write(path, "new")).to be_nil
      expect(File.read(path)).to eq("new")
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(Dir.children(dir)).to eq([ "data" ])
    end

    it "removes the temp file when the write fails" do
      allow(File).to receive(:rename).and_raise(Errno::EIO)
      expect { described_class.write(path, "x") }.to raise_error(Errno::EIO)
      expect(Dir.children(dir)).to eq([])
    end

    it "takes 8 threads writing at once" do
      contents = Array.new(8) { |i| "content #{i}\n" * 50 }
      threads = contents.map do |body|
        Thread.new { 20.times { described_class.write(path, body) } }
      end
      expect { threads.each(&:join) }.not_to raise_error
      expect(contents).to include(File.read(path))
      expect(Dir.children(dir)).to eq([ "data" ])
    end
  end

  describe ".locked" do
    it "serializes read-modify-write" do
      File.write(path, "0")
      threads = Array.new(4) do
        Thread.new do
          25.times do
            described_class.locked(path) { described_class.write(path, (File.read(path).to_i + 1).to_s) }
          end
        end
      end
      threads.each(&:join)
      expect(File.read(path)).to eq("100")
    end
  end
end
