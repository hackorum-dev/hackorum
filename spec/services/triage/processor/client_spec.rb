require "rails_helper"

RSpec.describe Triage::Processor::Client, :webmock do
  let(:client) { described_class.new(server: "http://srv:3000", token: "t") }
  let(:auth) { { "Authorization" => "Bearer t" } }
  let(:base) { "http://srv:3000/api/triage" }
  let(:error_class) { Lineage::Processor::Client::Error }
  let(:conflict_class) { Lineage::Processor::Client::Conflict }

  def parse_body(req)
    env = Rack::MockRequest.env_for("/", method: "POST", input: req.body, "CONTENT_TYPE" => req.headers["Content-Type"])
    Rack::Multipart.parse_multipart(env)
  end

  it "is a lineage client with the triage prefix" do
    stub = stub_request(:post, "#{base}/claims").to_return(status: 204)
    expect(client).to be_a(Lineage::Processor::Client)
    expect(client.claim(worker: "w")).to be_nil
    expect(stub).to have_been_requested
  end

  describe "#heartbeat" do
    it "posts and returns true on 204" do
      stub = stub_request(:post, "#{base}/claims/7/heartbeat").with(headers: auth).to_return(status: 204)
      expect(client.heartbeat(7)).to be(true)
      expect(stub).to have_been_requested
    end

    it "raises Conflict on 404 and 409" do
      stub_request(:post, "#{base}/claims/7/heartbeat").to_return(status: 409)
      expect { client.heartbeat(7) }.to raise_error(conflict_class)
      stub_request(:post, "#{base}/claims/7/heartbeat").to_return(status: 404)
      expect { client.heartbeat(7) }.to raise_error(conflict_class)
    end

    it "raises a plain Error on 500 and on transport errors" do
      stub_request(:post, "#{base}/claims/7/heartbeat").to_return(status: 500, body: "boom")
      expect { client.heartbeat(7) }.to raise_error(error_class, /500/) { |e| expect(e).not_to be_a(conflict_class) }
      stub_request(:post, "#{base}/claims/7/heartbeat").to_raise(Errno::ECONNREFUSED)
      expect { client.heartbeat(7) }.to raise_error(error_class, /ECONNREFUSED/)
    end
  end

  describe "#submit_result" do
    let(:all_bytes) { (0..255).map(&:chr).join.b }

    around { |ex| Dir.mktmpdir { |dir| @dir = dir; ex.run } }

    def write(name, bytes)
      File.join(@dir, name).tap { |p| File.binwrite(p, bytes) }
    end

    it "sends fields, the result and named files byte for byte" do
      parsed = nil
      stub = stub_request(:post, "#{base}/claims/7/result").with(headers: auth) { |req|
        parsed = parse_body(req)
        true
      }.to_return(status: 200, body: { status: "done" }.to_json)
      reply = client.submit_result(
        7, { exit_code: 0, duration_s: 1.5, failure_kind: nil },
        result_path: write("result.json", '{"a":1}'),
        files: { "test.patch" => write("p", all_bytes), "logs/17-debug.txt" => write("l", "log") }
      )
      expect(reply).to eq("status" => "done")
      expect(stub).to have_been_requested
      expect(parsed["exit_code"]).to eq("0")
      expect(parsed["duration_s"]).to eq("1.5")
      expect(parsed).not_to have_key("failure_kind")
      expect(parsed["result"][:tempfile].read).to eq('{"a":1}')
      expect(parsed["files"]["test.patch"][:filename]).to eq("test.patch")
      expect(parsed["files"]["test.patch"][:tempfile].binmode.read.b).to eq(all_bytes)
      expect(parsed["files"]["logs/17-debug.txt"][:filename]).to eq("17-debug.txt")
      expect(parsed["files"]["logs/17-debug.txt"][:tempfile].read).to eq("log")
    end

    it "scrubs string fields" do
      parsed = nil
      stub_request(:post, "#{base}/claims/7/result").with { |req|
        parsed = parse_body(req)
        true
      }.to_return(status: 200, body: "{}")
      tail = "ab\0c\xFFd\xC3\xA5".b
      client.submit_result(7, { exit_code: 1, stderr_tail: tail, error_message: "x\0y\xFF".dup.force_encoding("UTF-8") })
      expect(parsed["stderr_tail"].dup.force_encoding("UTF-8")).to eq("abcdå")
      expect(parsed["error_message"].dup.force_encoding("UTF-8")).to eq("xy")
    end

    it "rejects unsafe file names before any request" do
      path = write("f", "x")
      [ "a\"b", "a\nb", "a b", "", "x" * 101, "å" ].each do |name|
        expect { client.submit_result(7, { exit_code: 0 }, files: { name => path }) }.to raise_error(ArgumentError)
      end
      expect(a_request(:any, /srv/)).not_to have_been_made
    end

    it "raises Error for an unreadable file before any request" do
      expect {
        client.submit_result(7, { exit_code: 0 }, files: { "test.patch" => File.join(@dir, "missing") })
      }.to raise_error(error_class, /cannot read/)
      expect(a_request(:any, /srv/)).not_to have_been_made
    end

    it "raises Error for an unreadable result file before any request" do
      path = write("result.json", "{}")
      allow(File).to receive(:binread).and_call_original
      allow(File).to receive(:binread).with(path).and_raise(Errno::EACCES)
      expect { client.submit_result(7, { exit_code: 0 }, result_path: path) }.to raise_error(error_class, /cannot read/)
      expect(a_request(:any, /srv/)).not_to have_been_made
    end

    it "rejects bad field names before any request" do
      [ "Exit", "a b", "", "x" * 41, "a\"b" ].each do |k|
        expect { client.submit_result(7, { k => 1 }) }.to raise_error(ArgumentError)
      end
      expect { client.submit_result(7, { exit_code: 0, "x\ny": 1 }) }.to raise_error(ArgumentError)
      expect(a_request(:any, /srv/)).not_to have_been_made
    end

    it "keeps forged parts inside a field value" do
      parsed = nil
      stub_request(:post, "#{base}/claims/7/result").with { |req|
        parsed = parse_body(req)
        true
      }.to_return(status: 200, body: "{}")
      evil = "a\r\n--#{'x' * 8}\r\nContent-Disposition: form-data; name=\"files[test.patch]\"; filename=\"test.patch\"\r\n\r\nEVIL\r\n--"
      client.submit_result(7, { exit_code: 0, error_message: evil, stderr_tail: "caf\u00E9" },
                           files: { "test.patch" => write("p", all_bytes) })
      expect(parsed["files"].keys).to eq([ "test.patch" ])
      expect(parsed["files"]["test.patch"][:tempfile].binmode.read.b).to eq(all_bytes)
      expect(parsed["error_message"].dup.force_encoding("UTF-8")).to eq(evil)
      expect(parsed["stderr_tail"].dup.force_encoding("UTF-8")).to eq("caf\u00E9")
    end

    it "maps replies" do
      stub_request(:post, "#{base}/claims/7/result").to_return(status: 409)
      expect { client.submit_result(7, { exit_code: 1 }) }.to raise_error(conflict_class)
      stub_request(:post, "#{base}/claims/7/result").to_return(status: 404)
      expect { client.submit_result(7, { exit_code: 1 }) }.to raise_error(conflict_class)
      stub_request(:post, "#{base}/claims/7/result").to_return(status: 500)
      expect { client.submit_result(7, { exit_code: 1 }) }.to raise_error(error_class, /500/)
    end
  end

  describe "#preview_bundle" do
    around { |ex| Dir.mktmpdir { |dir| @dir = dir; ex.run } }

    it "writes the body" do
      stub_request(:get, "#{base}/topics/5/bundle").with(headers: auth).to_return(status: 200, body: "GZ")
      to = File.join(@dir, "b.tar.gz")
      expect(client.preview_bundle(5, to: to)).to eq(to)
      expect(File.binread(to)).to eq("GZ")
      expect(Dir.children(@dir)).to eq([ "b.tar.gz" ])
    end

    it "raises Conflict on 404 and Error otherwise, leaving no file" do
      to = File.join(@dir, "b.tar.gz")
      stub_request(:get, "#{base}/topics/5/bundle").to_return(status: 404)
      expect { client.preview_bundle("5", to: to) }.to raise_error(conflict_class)
      stub_request(:get, "#{base}/topics/5/bundle").to_return(status: 500)
      expect { client.preview_bundle(5, to: to) }.to raise_error(error_class) { |e| expect(e).not_to be_a(conflict_class) }
      expect(Dir.children(@dir)).to be_empty
    end

    it "does not double the file when the response block runs twice" do
      res = double(code: "200", body: nil)
      allow(res).to receive(:read_body).and_yield("AB").and_yield("CD")
      fake = Object.new
      fake.define_singleton_method(:request) { |_req, &blk| blk.call(res); blk.call(res) }
      allow(client).to receive(:http).and_return(fake)
      to = File.join(@dir, "b.tar.gz")
      client.preview_bundle(5, to: to)
      expect(File.binread(to)).to eq("ABCD")
    end

    it "does not double a lineage-style download either" do
      res = double(code: "200", body: nil)
      allow(res).to receive(:read_body).and_yield("AB")
      fake = Object.new
      fake.define_singleton_method(:request) { |_req, &blk| blk.call(res); blk.call(res) }
      allow(client).to receive(:http).and_return(fake)
      to = File.join(@dir, "d.tar.gz")
      client.download_bundle(7, to: to)
      expect(File.binread(to)).to eq("AB")
    end

    it "turns off Net::HTTP retries" do
      expect(client.send(:http).max_retries).to eq(0)
    end

    it "rejects a bad topic id" do
      expect { client.preview_bundle("5/../x", to: File.join(@dir, "b")) }.to raise_error(ArgumentError)
      expect { client.preview_bundle(nil, to: File.join(@dir, "b")) }.to raise_error(ArgumentError)
    end
  end
end
