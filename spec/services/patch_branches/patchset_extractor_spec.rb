require "rails_helper"
require "open3"

RSpec.describe PatchBranches::PatchsetExtractor do
  let(:message) { create(:message) }

  def add_attachment(name, content, content_type: "text/plain")
    create(:attachment, message: message, file_name: name, content_type: content_type,
           body: Base64.encode64(content))
  end

  def extract
    files = nil
    Dir.mktmpdir do |dir|
      files = described_class.new(message.reload).extract(dir)
      files = files.map { |f| [ File.basename(f), File.binread(f) ] }
    end
    files
  end

  it "writes patch attachments sorted by series number" do
    add_attachment("0002-b.patch", "two")
    add_attachment("0001-a.patch", "one")
    add_attachment("zzz.patch", "loose")
    expect(extract.map(&:first)).to eq([ "0001-a.patch", "0002-b.patch", "zzz.patch" ])
  end

  it "keeps directory components out of the extracted path" do
    add_attachment("../--example.patch.txt", "diff")
    Dir.mktmpdir do |dir|
      expect(described_class.new(message.reload).extract(dir)).to eq([ File.join(dir, "--example.patch") ])
    end
  end

  it "gunzips .gz attachments" do
    gz = StringIO.new
    Zlib::GzipWriter.wrap(gz) { |w| w.write("patched") }
    add_attachment("fix.patch.gz", gz.string)
    expect(extract).to eq([ [ "fix.patch", "patched" ] ])
  end

  it "refuses gzip output above the cap" do
    stub_const("#{described_class}::MAX_DECOMPRESSED", 100)
    gz = StringIO.new
    Zlib::GzipWriter.wrap(gz) { |w| w.write("x" * 1000) }
    add_attachment("bomb.patch.gz", gz.string)
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error, /exceeds/)
    end
  end

  it "bunzips .bz2 attachments and caps their output" do
    require "open3"
    compress = "import sys,bz2; sys.stdout.buffer.write(bz2.compress(sys.stdin.buffer.read()))"
    small, = Open3.capture2("python3", "-c", compress, stdin_data: "patched", binmode: true)
    add_attachment("fix.patch.bz2", small)
    expect(extract).to eq([ [ "fix.patch", "patched" ] ])

    stub_const("#{described_class}::MAX_DECOMPRESSED", 100)
    big, = Open3.capture2("python3", "-c", compress, stdin_data: "x" * 100_000, binmode: true)
    add_attachment("bomb.patch.bz2", big)
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error, /exceeds/)
    end
  end

  it "strips .txt wrappers" do
    add_attachment("fix.patch.txt", "content")
    expect(extract).to eq([ [ "fix.patch", "content" ] ])
  end

  it "ignores non-patch attachments" do
    add_attachment("0001-a.patch", "one")
    add_attachment("screenshot.png", "png data")
    expect(extract.map(&:first)).to eq([ "0001-a.patch" ])
  end

  it "raises when there is nothing to extract" do
    add_attachment("screenshot.png", "png data")
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error)
    end
  end

  it "raises on corrupt .gz content" do
    add_attachment("fix.patch.gz", "not actually gzip")
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error)
    end
  end

  # has_many :attachments carries no order, so postgres may hand back colliding
  # names either way round and the renaming would pick a different winner
  it "renames collisions by attachment id, whatever order the rows arrive in" do
    add_attachment("a.patch", "one")
    add_attachment("a.patch", "two")
    reversed = message.reload.attachments.to_a.reverse
    allow_any_instance_of(Message).to receive(:attachments).and_return(reversed)

    result = extract

    expect(result.to_h["a.patch"]).to eq("one")
    expect(result.to_h["1-a.patch"]).to eq("two")
  end

  it "keeps only the highest version when a message carries two series versions" do
    add_attachment("0001-a.patch", "old one")
    add_attachment("0002-b.patch", "old two")
    add_attachment("v2-0001-a.patch", "new one")
    add_attachment("v2-0002-b.patch", "new two")
    expect(extract).to eq([ [ "v2-0001-a.patch", "new one" ],
                            [ "v2-0002-b.patch", "new two" ] ])
  end

  it "raises on duplicate series numbers without version markers" do
    add_attachment("0001-a.patch", "one")
    add_attachment("0001-b.patch", "two")
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error, /ambiguous/)
    end
  end

  it "keeps a versioned series intact when there are no duplicates" do
    add_attachment("v3-0002-b.patch", "two")
    add_attachment("v3-0001-a.patch", "one")
    expect(extract.map(&:first)).to eq([ "v3-0001-a.patch", "v3-0002-b.patch" ])
  end

  it "does not treat a mid-name v token as a version marker" do
    add_attachment("0001-add-v2-protocol.patch", "one")
    add_attachment("0001-other.patch", "two")
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error, /no version markers/)
    end
  end

  it "raises when a reroll covers only part of the series" do
    add_attachment("0001-a.patch", "old one")
    add_attachment("0002-b.patch", "old two")
    add_attachment("v2-0001-a.patch", "new one")
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error, /does not cover/)
    end
  end

  it "does not count date-prefixed names as series numbers" do
    add_attachment("2024-fix-a.patch", "a")
    add_attachment("2024-fix-b.patch", "b")
    expect(extract.map(&:first)).to match_array([ "2024-fix-a.patch", "2024-fix-b.patch" ])
  end

  it "drops loose attachments with a different version marker" do
    add_attachment("0001-a.patch", "old")
    add_attachment("v2-0001-a.patch", "new")
    add_attachment("cleanup-v1.patch", "old loose")
    add_attachment("hotfix-v1", "old loose", content_type: "text/x-patch")
    add_attachment("extra.patch", "kept")
    expect(extract.map(&:first)).to match_array([ "v2-0001-a.patch", "extra.patch" ])
  end

  it "raises on a blank attachment body" do
    create(:attachment, message: message, file_name: "0001-a.patch", body: "")
    Dir.mktmpdir do |dir|
      expect { described_class.new(message.reload).extract(dir) }
        .to raise_error(described_class::Error)
    end
  end

  [ ".txt", "/.txt" ].each do |name|
    it "falls back to an attachment-id name for #{name.inspect}" do
      attachment = add_attachment(name, "content", content_type: "text/x-patch")
      expect(extract).to eq([ [ "attachment-#{attachment.id}.patch", "content" ] ])
    end
  end

  it "extracts nocfbot attachments only when asked" do
    add_attachment("delta.patch.nocfbot", "delta")
    expect { extract }.to raise_error(described_class::Error, /no patch attachments/)
    Dir.mktmpdir do |dir|
      files = described_class.new(message.reload, include_nocfbot: true).extract(dir)
      expect(files.map { |f| File.basename(f) }).to eq([ "delta.patch.nocfbot" ])
    end
  end

  describe "per-message extraction limits" do
    it "rejects too many raw candidates before loading bodies" do
      stub_const("#{described_class}::MAX_RAW_CANDIDATES", 3)
      4.times { |i| add_attachment("000#{i + 1}-a.patch", "x") }
      expect(Attachment).not_to receive(:where)

      Dir.mktmpdir do |dir|
        expect { described_class.new(message.reload).extract(dir) }
          .to raise_error(described_class::Error, /too many candidate patch attachments/)
      end
    end

    it "rejects too many selected files before loading bodies" do
      stub_const("#{described_class}::MAX_SELECTED_FILES", 2)
      3.times { |i| add_attachment("000#{i + 1}-a.patch", "x") }
      expect(Attachment).not_to receive(:where)

      Dir.mktmpdir do |dir|
        expect { described_class.new(message.reload).extract(dir) }
          .to raise_error(described_class::Error, /too many selected patch files/)
      end
    end

    it "rejects total selected raw byte_size before loading bodies (including compressed attachments)" do
      stub_const("#{described_class}::MAX_RAW_BYTES", 50)
      gz = StringIO.new
      Zlib::GzipWriter.wrap(gz) { |w| w.write("a" * 30) }
      add_attachment("0001-a.patch.gz", gz.string)
      add_attachment("0002-b.patch", "b" * 40)
      expect(Attachment).not_to receive(:where)

      Dir.mktmpdir do |dir|
        expect { described_class.new(message.reload).extract(dir) }
          .to raise_error(described_class::Error, /raw patchset size/)
      end
    end

    it "enforces raw byte limit on decoded body even if metadata byte_size is stale" do
      stub_const("#{described_class}::MAX_RAW_BYTES", 50)
      att = add_attachment("0001-a.patch", "x" * 100)
      att.update_column(:byte_size, 10)

      Dir.mktmpdir do |dir|
        expect { described_class.new(message.reload).extract(dir) }
          .to raise_error(described_class::Error, /raw patchset size/)
      end
    end

    it "enforces wrapper layer limit of 4" do
      gz = ->(data) { io = StringIO.new; Zlib::GzipWriter.wrap(io) { |w| w.write(data) }; io.string }
      add_attachment("ok.patch.txt.gz.txt.gz", gz.call(gz.call("hello")), content_type: "text/x-patch")
      expect(extract).to eq([ [ "ok.patch", "hello" ] ])

      msg2 = create(:message)
      create(:attachment, message: msg2, file_name: "deep.patch.txt.txt.txt.txt.txt",
             content_type: "text/x-patch", body: Base64.encode64("hello"))
      Dir.mktmpdir do |dir|
        expect { described_class.new(msg2.reload).extract(dir) }
          .to raise_error(described_class::Error, /wrapper layer limit/)
      end
    end

    it "charges both intermediate and final decompression layers against the shared budget" do
      stub_const("#{described_class}::MAX_DECOMPRESSED", 150)
      gz1 = StringIO.new
      Zlib::GzipWriter.wrap(gz1) { |w| w.write("x" * 100) } # final: 100 bytes
      gz2 = StringIO.new
      Zlib::GzipWriter.wrap(gz2) { |w| w.write(gz1.string) } # intermediate: ~40 bytes
      # Add an uncompressed attachment of 30 bytes so intermediate + final + uncompressed > 150
      add_attachment("0001-a.patch.gz.gz", gz2.string, content_type: "text/x-patch")
      add_attachment("0002-b.patch", "y" * 30)

      Dir.mktmpdir do |dir|
        expect { described_class.new(message.reload).extract(dir) }
          .to raise_error(described_class::Error, /exceeds limit/)
      end
    end

    it "counts patches across bare diffs and multi-commit mbox files against MAX_PATCHES" do
      stub_const("#{described_class}::MAX_PATCHES", 3)
      mbox = (1..3).map { |i| "From #{'a' * 40} Mon Sep 17 00:00:00 2001\nFrom: A <a@b>\nSubject: p#{i}\n\nbody\n" }.join
      add_attachment("0001-series.patch", mbox)
      add_attachment("0002-extra.patch", "diff --git a/a b/a\n")

      Dir.mktmpdir do |dir|
        expect { described_class.new(message.reload).extract(dir) }
          .to raise_error(described_class::Error, /patch count/)
      end
    end

    it "rejects binary patches exceeding MAX_BINARY_PAYLOAD_BYTES" do
      stub_const("#{described_class}::MAX_BINARY_PAYLOAD_BYTES", 500)
      add_attachment("0001-bin.patch", "diff --git a/a b/a\nGIT binary patch\nliteral 600\nA00000\n\n")

      Dir.mktmpdir do |dir|
        expect { described_class.new(message.reload).extract(dir) }
          .to raise_error(described_class::Error, /binary patch payload size/)
      end
    end

    it "handles adversarial long filenames in linear time" do
      long_name = ("0001-" * 5_000) + "x.patch"
      digits_only = ("0" * 50_000) + "x.patch"
      ones_dash = ("1" * 10_000) + "x-.patch"
      add_attachment(long_name, "diff")
      extractor = described_class.new(message.reload)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(extractor.send(:series_number, long_name)).to eq(1)
      expect(extractor.send(:series_number, digits_only)).to be_nil
      expect(extractor.send(:series_number, ones_dash)).to be_nil
      expect(extractor.send(:sort_patch_files, [ long_name, digits_only ])).to eq([ long_name, digits_only ])
      expect(extract.size).to eq(1)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
    end

    it "checks deadline after scanning the final attachment" do
      add_attachment("one.patch", "one")
      clock = 0.0
      allow(PatchBranches::GitRepo).to receive(:monotonic_now) { clock }
      allow_any_instance_of(PatchBranches::BinaryPatchScanner).to receive(:scan_string) { clock = 31.0 }

      expect { extract }.to raise_error(described_class::Error, /deadline/)
    end

    it "preserves series order for a long filename shortened on disk" do
      add_attachment("0001-" + ("a" * 195) + ".patch", "first")
      add_attachment("0002-b.patch", "second")

      expect(extract.map(&:last)).to eq(%w[first second])
    end

    it "streams python3 bz2 fallback with bounded max_length" do
      compress = "import sys,bz2; sys.stdout.buffer.write(bz2.compress(sys.stdin.buffer.read()))"
      small, = Open3.capture2("python3", "-c", compress, stdin_data: "patched", binmode: true)
      add_attachment("fallback.patch.bz2", small)
      allow_any_instance_of(described_class).to receive(:capped_capture).and_wrap_original do |orig, *cmd, **kw|
        raise Errno::ENOENT if cmd.first == "bzip2"
        orig.call(*cmd, **kw)
      end

      expect(extract).to eq([ [ "fallback.patch", "patched" ] ])
    end
  end
end
