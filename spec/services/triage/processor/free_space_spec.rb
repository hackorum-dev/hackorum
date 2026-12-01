require "rails_helper"

RSpec.describe Triage::Processor::FreeSpace do
  let(:status) { Struct.new(:ok) { def success? = ok } }
  let(:head) { "Filesystem     1024-blocks      Used Available Capacity Mounted on\n" }

  it "reads the available kB of the second line as GB" do
    expect(described_class.parse("#{head}/dev/nvme0n1p2   488281250 123456789 31457280      26% /srv\n")).to eq(30.0)
  end

  it "reads a line whose filesystem and mount point have spaces" do
    expect(described_class.parse("#{head}my fs 100 50 1048576 5% /srv/a b\n")).to eq(1.0)
  end

  it "raises Error for output it does not understand" do
    [ "", head, "#{head}/dev/x 1 2 - - /\n" ].each do |text|
      expect { described_class.parse(text) }.to raise_error(described_class::Error), text.inspect
    end
  end

  it "runs df -Pk on the path through an argv array" do
    argv = nil
    run = ->(a) { argv = a; [ "#{head}/dev/x 10 5 2097152 50% /\n", "", status.new(true) ] }
    expect(described_class.gb("/srv/triage", run:)).to eq(2.0)
    expect(argv).to eq([ "df", "-Pk", "--", "/srv/triage" ])
  end

  it "raises Error when df fails or can not be run" do
    failing = ->(_) { [ "", "df: /nope: No such file or directory\n", status.new(false) ] }
    expect { described_class.gb("/nope", run: failing) }.to raise_error(described_class::Error, "df failed: df: /nope: No such file or directory")
    missing = ->(_) { raise Errno::ENOENT, "df" }
    expect { described_class.gb("/x", run: missing) }.to raise_error(described_class::Error)
  end

  it "measures a real directory" do
    expect(described_class.gb(Dir.tmpdir)).to be > 0
  end
end
