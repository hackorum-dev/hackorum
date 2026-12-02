require "rails_helper"

RSpec.describe Triage::Processor::HostFile do
  let(:dir) { Dir.mktmpdir("hostfile") }
  let(:path) { File.join(dir, "data") }

  after { FileUtils.rm_rf(dir) }

  describe ".write" do
    it "replaces the file and leaves no temp file" do
      File.write(path, "old")
      expect(described_class.write(path, "new")).to be_nil
      expect(File.read(path)).to eq("new")
      expect(Dir.children(dir)).to eq([ "data" ])
    end

    it "keeps the mode" do
      described_class.write(path, "x")
      expect(File.stat(path).mode & 0o777).to eq(0o600)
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
    it "returns the block value" do
      expect(described_class.locked(path) { 42 }).to eq(42)
    end

    it "serializes read-modify-write" do
      File.write(path, "0")
      threads = Array.new(8) do
        Thread.new do
          50.times do
            described_class.locked(path) { described_class.write(path, (File.read(path).to_i + 1).to_s) }
          end
        end
      end
      threads.each(&:join)
      expect(File.read(path)).to eq("400")
    end
  end
end
