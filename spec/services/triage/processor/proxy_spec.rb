require "rails_helper"
require "socket"
require "tmpdir"
require "timeout"

RSpec.describe Triage::Processor::Proxy do
  let(:dir) { Dir.mktmpdir("p") }
  let(:socket_path) { File.join(dir, "s.sock") }
  let(:log_path) { File.join(dir, "proxy.log") }
  let(:calls) { [] }
  let(:upstream) { TCPServer.new("127.0.0.1", 0) }
  let(:upstream_port) { upstream.addr[1] }
  let(:extra) { TCPServer.new("127.0.0.1", 0) }
  let(:connect) do
    lambda do |host, port|
      calls << [ host, port ]
      TCPSocket.new("127.0.0.1", host == "127.0.0.1" ? port : upstream_port)
    end
  end
  let(:hosts) { [ "127.0.0.1:#{upstream_port}", "127.0.0.1:#{extra.addr[1]}", "aicode.googleapis.com:443" ] }
  let(:options) { {} }
  let(:proxy) { described_class.new(socket_path: socket_path, allow: hosts, log_path: log_path, connect: connect, **options) }
  let(:clients) { [] }
  let(:upstream_conns) { Queue.new }

  before do
    stub_const("Triage::Processor::Proxy::DEFAULT_CONNECT", ->(*) { raise "default connect must not run in specs" })
  end

  before do
    Thread.new do
      loop do
        conn = upstream.accept
        upstream_conns << conn
        Thread.new do
          while (data = conn.readpartial(4096) rescue nil)
            conn.write(data)
          end
          conn.close rescue nil
        end
      end
    rescue IOError, SystemCallError
      nil
    end
  end

  after do
    proxy.stop
    clients.each { |c| c.close unless c.closed? }
    upstream.close unless upstream.closed?
    extra.close unless extra.closed?
    FileUtils.remove_entry(dir)
  end

  def open_client
    UNIXSocket.new(socket_path).tap { |c| clients << c }
  end

  def read_status(client)
    Timeout.timeout(3) do
      status = client.gets.to_s
      nil until client.gets.to_s.chomp.empty?
      status
    end
  end

  def request(raw)
    c = open_client
    c.write(raw)
    status = read_status(c)
    [ c, status ]
  end

  ESTABLISHED = "HTTP/1.1 200 Connection established\r\n\r\n".freeze

  def connect_line(target) = "CONNECT #{target} HTTP/1.1\r\nHost: #{target}\r\n\r\n"

  def await(timeout = 3)
    Timeout.timeout(timeout) { sleep 0.01 until yield }
  end

  def log_lines
    File.exist?(log_path) ? File.read(log_path).lines.map(&:chomp) : []
  end

  def log_texts(path = log_path)
    (File.exist?(path) ? File.read(path).lines : []).map { |l| l.chomp.sub(/\A\S+ /, "") }
  end

  def read_all(client)
    Timeout.timeout(3) { client.read }
  end

  before { proxy.start }

  it "relays an allowed CONNECT both ways" do
    c, status = request(connect_line("127.0.0.1:#{upstream_port}"))
    expect(status).to start_with("HTTP/1.1 200")
    c.write("hello")
    expect(Timeout.timeout(3) { c.readpartial(5) }).to eq("hello")
    expect(calls).to eq([ [ "127.0.0.1", upstream_port ] ])
  end

  it "answers 200 with exactly the status line and an empty head" do
    c = open_client
    c.write(connect_line("127.0.0.1:#{upstream_port}"))
    expect(Timeout.timeout(3) { c.read(ESTABLISHED.bytesize) }).to eq(ESTABLISHED)
  end

  it "lets the client half-close and still gets the upstream answer" do
    Thread.new do
      conn = extra.accept
      data = conn.read
      sleep 0.2
      conn.write("reply:#{data}")
      conn.close
    end
    c, status = request(connect_line("127.0.0.1:#{extra.addr[1]}"))
    expect(status).to start_with("HTTP/1.1 200")
    c.write("ping")
    c.shutdown(Socket::SHUT_WR)
    expect(read_all(c)).to eq("reply:ping")
  end

  it "forwards bytes that arrive together with the request head" do
    c, status = request(connect_line("127.0.0.1:#{upstream_port}") + "early")
    expect(status).to start_with("HTTP/1.1 200")
    expect(Timeout.timeout(3) { c.readpartial(5) }).to eq("early")
  end

  it "refuses a host that is not listed with 403 and does not connect" do
    _, status = request(connect_line("example.com:443"))
    expect(status).to start_with("HTTP/1.1 403")
    expect(calls).to be_empty
  end

  it "refuses a host that only ends with an allowed name" do
    %w[xaicode.googleapis.com:443 aicode.googleapis.com.evil.net:443].each do |t|
      _, status = request(connect_line(t))
      expect(status).to start_with("HTTP/1.1 403")
    end
    expect(calls).to be_empty
  end

  it "refuses the allowed host on another port" do
    _, status = request(connect_line("aicode.googleapis.com:8443"))
    expect(status).to start_with("HTTP/1.1 403")
    expect(calls).to be_empty
  end

  it "refuses an IP literal that is not listed" do
    _, status = request(connect_line("10.0.0.1:443"))
    expect(status).to start_with("HTTP/1.1 403")
    expect(calls).to be_empty
  end

  it "answers 405 to GET http://example.com/" do
    _, status = request("GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n")
    expect(status).to start_with("HTTP/1.1 405")
    expect(calls).to be_empty
    await { log_texts.any? }
    expect(log_texts).to eq([ "DENY GET http://example.com/ HTTP/1.1" ])
  end

  it "answers 400 to garbage" do
    _, status = request("\x00\x01garbage\r\n\r\n")
    expect(status).to start_with("HTTP/1.1 400")
    await { log_texts.any? }
    expect(log_texts).to eq([ "DENY ??garbage" ])
  end

  it "answers 400 and logs DENY for a port out of range" do
    [ "CONNECT aicode.googleapis.com:0 HTTP/1.1", "CONNECT aicode.googleapis.com:65536 HTTP/1.1" ].each do |line|
      _, status = request("#{line}\r\n\r\n")
      expect(status).to start_with("HTTP/1.1 400")
    end
    await { log_texts.size >= 2 }
    expect(log_texts).to eq([ "DENY CONNECT aicode.googleapis.com:0 HTTP/1.1", "DENY CONNECT aicode.googleapis.com:65536 HTTP/1.1" ])
    expect(calls).to be_empty
  end

  it "answers 400 to malformed CONNECT lines" do
    [
      "CONNECT [::1]:443 HTTP/1.1", "CONNECT user@aicode.googleapis.com:443 HTTP/1.1",
      "CONNECT aicode.googleapis.com HTTP/1.1", "CONNECT aicode.googleapis.com:443/x HTTP/1.1",
      "CONNECT  aicode.googleapis.com:443 HTTP/1.1", "CONNECT aicode.googleapis.com:443 HTTP/2",
      "CONNECT #{'a' * 254}:443 HTTP/1.1"
    ].each do |line|
      _, status = request("#{line}\r\n\r\n")
      expect(status).to start_with("HTTP/1.1 400"), line
    end
    expect(calls).to be_empty
    await { log_texts.size >= 7 }
    expect(log_texts.size).to eq(7)
    expect(log_texts).to all(start_with("DENY CONNECT"))
  end

  it "answers 400 to smuggling attempts without connecting" do
    p = upstream_port
    [
      "connect 127.0.0.1:#{p} HTTP/1.1", " CONNECT 127.0.0.1:#{p} HTTP/1.1",
      "CONNECT\t127.0.0.1:#{p} HTTP/1.1", "CONNECT 127.0.0.1\x00:#{p} HTTP/1.1",
      "CONNECT 127.0.0.1:#{p}@evil:443 HTTP/1.1", "CONNECT 127.0.0.1:+#{p} HTTP/1.1",
      "GET / HTTP/1.1\nCONNECT 127.0.0.1:#{p} HTTP/1.1"
    ].each do |line|
      _, status = request("#{line}\r\n\r\n")
      expect(status).to start_with("HTTP/1.1 400"), line.inspect
    end
    expect(calls).to be_empty
  end

  it "decides on the request line only, not on a Host header" do
    _, status = request("CONNECT evil.example:443 HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n")
    expect(status).to start_with("HTTP/1.1 403")
    expect(calls).to be_empty
  end

  it "writes one safe log line for a request line with newline and escape characters" do
    request("GET /a\nb\e[31m HTTP/1.1\r\n\r\n")
    await { log_texts.any? }
    expect(log_texts).to eq([ "DENY GET /a?b?[31m HTTP/1.1" ])
    expect(log_lines.size).to eq(1)
  end

  it "answers 400 to a head over 8192 bytes" do
    _, status = request("CONNECT aicode.googleapis.com:443 HTTP/1.1\r\nX: #{'a' * 9000}\r\n\r\n")
    expect(status).to start_with("HTTP/1.1 400")
    expect(calls).to be_empty
    await { log_texts.any? }
    expect(log_texts).to eq([ "ERROR head too large" ])
  end

  it "matches the host case-insensitively" do
    _, status = request(connect_line("AICode.GoogleAPIs.com:443"))
    expect(status).to start_with("HTTP/1.1 200")
    expect(calls).to eq([ [ "AICode.GoogleAPIs.com", 443 ] ])
    expect(proxy.allowed?("AICODE.googleapis.COM", 443)).to be true
    expect(proxy.allowed?("aicode.googleapis.com", 80)).to be false
  end

  it "logs ALLOW and DENY lines" do
    request(connect_line("127.0.0.1:#{upstream_port}"))
    request(connect_line("example.com:443"))
    await { log_lines.size >= 2 }
    expect(log_lines[0]).to match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z ALLOW 127\.0\.0\.1:#{upstream_port}\z/)
    expect(log_lines[1]).to match(/\A\S+Z DENY example\.com:443\z/)
  end

  it "does not resolve a denied host name" do
    request(connect_line("never-resolve.invalid:443"))
    expect(calls).to be_empty
  end

  it "answers 502 and logs ERROR when the upstream refuses" do
    closed = TCPServer.new("127.0.0.1", 0)
    port = closed.addr[1]
    closed.close
    p2 = described_class.new(socket_path: File.join(dir, "b.sock"), allow: [ "127.0.0.1:#{port}" ], log_path: log_path,
                             connect: ->(h, pt) { TCPSocket.new(h, pt) })
    p2.start
    c = UNIXSocket.new(File.join(dir, "b.sock"))
    c.write(connect_line("127.0.0.1:#{port}"))
    expect(read_status(c)).to start_with("HTTP/1.1 502")
    await { log_lines.any? { |l| l.include?(" ERROR ") } }
  ensure
    c&.close
    p2&.stop
  end

  it "makes log lines safe for control characters and long hosts" do
    request("GET /#{"\x01" * 5}#{'z' * 400} HTTP/1.1\r\n\r\n")
    await { log_lines.any? }
    expect(log_lines.first.length).to be < 400
    expect(log_lines.first).not_to match(/[^\x20-\x7e]/)
  end

  describe "with a short head timeout" do
    let(:options) { { head_timeout: 0.2 } }

    it "drops a client that sends nothing after the head timeout" do
      c = open_client
      expect(read_status(c)).to start_with("HTTP/1.1 400")
      expect(Timeout.timeout(3) { c.read }).to eq("")
      expect(log_texts).to eq([ "ERROR head timeout" ])
    end

    it "does not let a slow sender extend the head timeout" do
      c = open_client
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      writer = Thread.new do
        200.times do
          c.write("X")
          sleep 0.05
        end
      rescue IOError, SystemCallError
        nil
      end
      status = read_status(c)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      writer.kill
      expect(status).to start_with("HTTP/1.1 400")
      expect(elapsed).to be_between(0.15, 1.0)
    end
  end

  describe "with a small connection cap" do
    let(:options) { { max_connections: 2 } }

    it "answers 503 to the connection over the cap" do
      open_client
      open_client
      c, status = request("")
      expect(status).to start_with("HTTP/1.1 503")
      expect(Timeout.timeout(3) { c.read }).to eq("")
      await { log_texts.any? }
      expect(log_texts).to eq([ "ERROR over connection cap" ])
    end

    it "releases the slot of every finished connection" do
      5.times do
        c, status = request(connect_line("example.com:443"))
        expect(status).to start_with("HTTP/1.1 403")
        expect(read_all(c)).to eq("")
      end
    end
  end

  describe "with a small log cap" do
    let(:options) { { max_log_bytes: 300 } }

    it "writes one last line and nothing after it" do
      10.times { request(connect_line("example.com:443")) }
      await { log_texts.last == "ERROR log full" }
      size = File.size(log_path)
      expect(size).to be < 300 + 60
      expect(log_texts.count("ERROR log full")).to eq(1)
      request(connect_line("example.com:443"))
      expect(File.size(log_path)).to eq(size)
    end
  end

  describe "with handlers stuck in a slow connect" do
    let(:options) { { stop_timeout: 0.3 } }
    let(:connect) { ->(host, port) { calls << [ host, port ]; sleep 30 } }

    it "stop returns after the deadline and kills the handlers" do
      cs = 3.times.map do
        c = open_client
        c.write(connect_line("127.0.0.1:#{upstream_port}"))
        c
      end
      await { calls.size == 3 }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      proxy.stop
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.5
      cs.each { |c| expect(read_all(c)).to be_empty }
    end
  end

  it "keeps accepting after an accept error and logs it" do
    errors = 0
    allow(UNIXServer).to receive(:new).and_wrap_original do |m, *args|
      m.call(*args).tap do |srv|
        allow(srv).to receive(:accept).and_wrap_original do |am|
          errors += 1
          raise Errno::EMFILE if errors == 1

          am.call
        end
      end
    end
    p5 = described_class.new(socket_path: File.join(dir, "e.sock"), allow: [], log_path: log_path).start
    c = UNIXSocket.new(File.join(dir, "e.sock"))
    c.write(connect_line("example.com:443"))
    expect(read_status(c)).to start_with("HTTP/1.1 403")
    expect(log_texts).to include("ERROR accept: Errno::EMFILE")
  ensure
    c&.close
    p5&.stop
  end

  it "survives a client that closes early" do
    open_client.close
    c = open_client
    c.write("CONNECT 127.0.0.1")
    c.close
    _, status = request(connect_line("example.com:443"))
    expect(status).to start_with("HTTP/1.1 403")
  end

  it "stop removes the socket and ends open relays" do
    c, status = request(connect_line("127.0.0.1:#{upstream_port}"))
    expect(status).to start_with("HTTP/1.1 200")
    proxy.stop
    expect(File.exist?(socket_path)).to be false
    expect(Timeout.timeout(3) { c.read }).to eq("")
  end

  it "stop is safe to call twice and before start" do
    fresh = described_class.new(socket_path: File.join(dir, "f.sock"), allow: [], log_path: log_path)
    expect { fresh.stop }.not_to raise_error
    fresh.start
    fresh.stop
    expect { fresh.stop }.not_to raise_error
  end

  it "creates the socket with mode 0600 and its parent dir" do
    nested = Dir.mktmpdir("p")
    path = File.join(nested, "sub", "s.sock")
    p3 = described_class.new(socket_path: path, allow: [], log_path: File.join(nested, "l.log"))
    expect(p3.start).to equal(p3)
    expect(File.stat(path).mode & 0o777).to eq(0o600)
  ensure
    p3&.stop
    FileUtils.remove_entry(nested) if nested
  end

  it "removes a stale socket file on start" do
    path = File.join(dir, "stale.sock")
    UNIXServer.new(path).close
    p4 = described_class.new(socket_path: path, allow: [], log_path: log_path)
    expect { p4.start }.not_to raise_error
  ensure
    p4&.stop
  end

  describe "with the shipped allow list of agy" do
    let(:hosts) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "agy").allow }

    it "lets the model hosts through and refuses the others agy asks for, and the hackorum site" do
      %w[daily-cloudcode-pa.googleapis.com cloudcode-pa.googleapis.com www.googleapis.com oauth2.googleapis.com].each do |host|
        expect(proxy.allowed?(host, 443)).to be(true), host
      end
      %w[hackorum.dev play.googleapis.com aicode.googleapis.com lh3.googleusercontent.com].each do |host|
        _, status = request(connect_line("#{host}:443"))
        expect(status).to start_with("HTTP/1.1 403"), host
      end
      expect(calls).to be_empty
    end

    it "answers 405 to a plain proxy request for any host" do
      _, status = request("GET http://hackorum.dev/api/v1/topics HTTP/1.1\r\n\r\n")
      expect(status).to start_with("HTTP/1.1 405")
      expect(calls).to be_empty
    end
  end

  describe "with the shipped allow list of codex" do
    let(:hosts) { Triage::Processor::Config.load(Triage::Processor::Config::DEFAULT_PATH, runner: "codex").allow }

    it "lets the model and login hosts through and refuses the others" do
      %w[chatgpt.com auth.openai.com].each { |host| expect(proxy.allowed?(host, 443)).to be(true), host }
      %w[hackorum.dev ab.chatgpt.com api.openai.com www.googleapis.com].each do |host|
        _, status = request(connect_line("#{host}:443"))
        expect(status).to start_with("HTTP/1.1 403"), host
      end
      expect(calls).to be_empty
    end
  end
end
