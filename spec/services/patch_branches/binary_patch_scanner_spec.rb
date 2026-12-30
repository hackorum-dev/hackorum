require "rails_helper"

RSpec.describe PatchBranches::BinaryPatchScanner do
  around do |example|
    Dir.mktmpdir { |dir| @dir = dir; example.run }
  end

  let(:fixture) { GitFixtureRepo.new(@dir) }
  let(:repo) { PatchBranches::GitRepo.new(fixture.path) }

  def encode_base85(data)
    alphabet = described_class::BASE85_ALPHABET
    lines = []
    offset = 0
    while offset < data.bytesize
      chunk = data.byteslice(offset, 52)
      offset += chunk.bytesize
      prefix = chunk.bytesize <= 26 ? (64 + chunk.bytesize).chr : (96 + chunk.bytesize - 26).chr
      line = +prefix
      i = 0
      while i < chunk.bytesize
        part = chunk.byteslice(i, 4).ljust(4, "\0".b)
        val = part.unpack1("N")
        digits = []
        5.times do
          digits << alphabet[val % 85]
          val /= 85
        end
        line << digits.reverse.join
        i += 4
      end
      lines << line
    end
    lines.join("\n")
  end

  def encode_varint(n)
    out = +"".b
    loop do
      byte = n & 0x7f
      n >>= 7
      byte |= 0x80 if n > 0
      out << byte.chr(Encoding::BINARY)
      break if n == 0
    end
    out
  end

  it "parses real git diff --binary literal and delta patches accurately" do
    original = (0..255).map(&:chr).join * 16 # 4096 bytes
    modified = original.dup
    modified[100, 10] = "PATCHED!!!"
    modified << ("Z" * 1024) # 5120 bytes

    base = fixture.commit(subject: "base", files: { "blob.bin" => original })
    after = fixture.commit(subject: "mod", files: { "blob.bin" => modified })
    diff = repo.run!("diff", "--binary", base, after, raw: true).stdout

    expect(diff).to include("GIT binary patch")
    scanner = described_class.new(limit: 100_000)
    total = scanner.scan_string(diff)

    # delta target size is 5120 (forward) + 4096 (reverse)
    expect(total).to be >= 5120
  end

  it "charges max(delta_size, target_size) for delta blocks and rejects over limit" do
    header = encode_varint(100) + encode_varint(10_000_000) + "\x01x".b
    compressed = Zlib::Deflate.deflate(header)
    patch = <<~PATCH
      diff --git a/a.bin b/a.bin
      GIT binary patch
      delta #{compressed.bytesize}
      #{encode_base85(compressed)}

    PATCH

    scanner = described_class.new(limit: 1_000_000)
    expect { scanner.scan_string(patch) }
      .to raise_error(described_class::Error, /exceeds limit/)
  end

  it "bounds inflated zlib output on a delta bomb without expanding it in memory" do
    # 5 MiB of zeros compresses to ~5 KiB, all varint continuation bits (0x80)
    # so varints never terminate and the 64-byte inflated cap triggers immediately
    bomb_payload = ("\x80".b * 1_000_000)
    compressed = Zlib::Deflate.deflate(bomb_payload, Zlib::BEST_COMPRESSION)
    patch = <<~PATCH
      GIT binary patch
      delta #{compressed.bytesize}
      #{encode_base85(compressed)}

    PATCH

    scanner = described_class.new(limit: 32 * 1024 * 1024)
    expect { scanner.scan_string(patch) }
      .to raise_error(described_class::Error, /delta header|truncated|exceeds/)
  end

  it "rejects missing or unparseable literal/delta headers" do
    [
      "GIT binary patch\n\n",
      "GIT binary patch\nliteral notanumber\n",
      "GIT binary patch\nunknown 10\n",
      "GIT binary patch\ndelta 10\n!!!invalid base85!!!\n\n"
    ].each do |bad|
      expect { described_class.new(limit: 1024).scan_string(bad) }
        .to raise_error(described_class::Error)
    end
  end

  it "accumulates literal sizes across multiple files against the shared limit" do
    p1 = "GIT binary patch\nliteral 600\nA00000\n\n"
    p2 = "GIT binary patch\nliteral 600\nA00000\n\n"

    scanner = described_class.new(limit: 1000)
    expect(scanner.scan_string(p1)).to eq(600)
    expect { scanner.scan_string(p2) }
      .to raise_error(described_class::Error, /exceeds limit/)
  end

  it "bounds actual inflated total_out to 64 bytes on complete and incomplete headers" do
    scanner = described_class.new(limit: 10_000)

    complete = scanner.send(:new_delta_inflator)
    buf = +"".b
    expect(scanner.send(:feed_delta, complete, buf, Zlib.deflate("ab" * 500))).to be(true)
    expect(buf.bytesize).to be <= 64
    expect(complete.total_out).to eq(2)

    incomplete = scanner.send(:new_delta_inflator)
    buf2 = +"".b
    expect { scanner.send(:feed_delta, incomplete, buf2, Zlib.deflate("\x80".b * 1000)) }
      .to raise_error(described_class::Error, /exceeds 64 bytes/)
    expect(incomplete.total_out).to be <= 64
  end

  it "decodes stored, fixed, and dynamic Huffman streams up to 64 bytes accurately" do
    cases = [
      [ 0, (0..255).to_a.pack("C*") * 2, 0, Zlib::DEFAULT_STRATEGY ],
      [ 1, "hello world " * 20, 6, Zlib::FIXED ],
      [ 2, "abcd" * 3000, 9, Zlib::DEFAULT_STRATEGY ]
    ]
    cases.each do |expected_btype, raw, lvl, strat|
      deflater = Zlib::Deflate.new(lvl, Zlib::MAX_WBITS, Zlib::DEF_MEM_LEVEL, strat)
      comp = deflater.deflate(raw, Zlib::FINISH)
      deflater.close
      expect((comp.getbyte(2) >> 1) & 3).to eq(expected_btype)

      inflator = described_class::BoundedZlibInflate.new(max_output: 64)
      out = +"".b
      comp.bytes.each_slice(5) { |sl| out << inflator.inflate(sl.pack("C*")) }
      expect(out).to eq(raw.byteslice(0, 64))
      expect(inflator.total_out).to eq(64)
    end
  end

  it "reads a valid delta across many empty stored blocks without an artificial compressed-input cutoff" do
    original = "abcd" * 20
    base = fixture.commit(subject: "base", files: { "a.bin" => original })
    dest = repo.run!("hash-object", "--stdin", stdin: "XY").stdout.strip
    src = repo.run!("rev-parse", "#{base}:a.bin").stdout.strip
    delta = encode_varint(original.size) + encode_varint(2) + "\x02XY".b
    stream = Zlib.deflate(delta)
    stream.insert(2, "\x00\x00\x00\xff\xff".b * 3300)
    expect(Zlib.inflate(stream)).to eq(delta)

    patch = "diff --git a/a.bin b/a.bin\nindex #{src}..#{dest} 100644\n" \
            "GIT binary patch\ndelta #{delta.bytesize}\n#{encode_base85(stream)}\n\n"
    repo.run!("apply", "--binary", "-", stdin: patch)
    expect(File.binread(File.join(@dir, "a.bin"))).to eq("XY")
    expect(described_class.new(limit: 10_000).scan_string(patch)).to eq(delta.bytesize)
  end

  it "treats trailing prose starting with literal or delta after a binary block as outside" do
    patch = "diff --git a/x b/x\nGIT binary patch\nliteral 0\nHcmV?d00001\n\ndelta notes\n"
    expect(described_class.new(limit: 1024).scan_string(patch)).to eq(0)
  end
end
