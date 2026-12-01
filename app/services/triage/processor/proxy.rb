require "socket"
require "time"
require "fileutils"

module Triage
  module Processor
    class Proxy
      MAX_HEAD = 8192
      CONNECT_LINE = %r{\ACONNECT ([A-Za-z0-9.-]{1,253}):([0-9]{1,5}) HTTP/1\.[01]\z}
      OTHER_LINE = %r{\A[A-Z]+ \S+ HTTP/1\.[01]\z}
      DEFAULT_CONNECT = ->(host, port) { TCPSocket.new(host, port, connect_timeout: 15) }

      ESTABLISHED = "HTTP/1.1 200 Connection established\r\n\r\n".freeze

      STATUS = {
        400 => "Bad Request", 403 => "Forbidden",
        405 => "Method Not Allowed", 502 => "Bad Gateway", 503 => "Service Unavailable"
      }.freeze

      def initialize(socket_path:, allow:, log_path:, connect: DEFAULT_CONNECT, head_timeout: 10, max_connections: 64,
                     stop_timeout: 3, max_log_bytes: 5 * 1024 * 1024)
        @socket_path = socket_path
        @allow = allow.map { |a| a.to_s.downcase }.to_set
        @log_path = log_path
        @connect = connect
        @head_timeout = head_timeout
        @max_connections = max_connections
        @stop_timeout = stop_timeout
        @max_log_bytes = max_log_bytes
        @log_bytes = 0
        @log_full = false
        @mutex = Mutex.new
        @log_mutex = Mutex.new
        @conns = Set.new
        @threads = Set.new
        @server = nil
        @log = nil
        @accept_thread = nil
        @stopping = false
      end

      def allowed?(host, port)
        @allow.include?("#{host.to_s.downcase}:#{port}")
      end

      def start
        FileUtils.mkdir_p(File.dirname(@socket_path))
        FileUtils.mkdir_p(File.dirname(@log_path))
        FileUtils.rm_f(@socket_path)
        @stopping = false
        @log_bytes = 0
        @log_full = false
        @log = File.open(@log_path, "a")
        @log.sync = true
        @server = UNIXServer.new(@socket_path)
        File.chmod(0o600, @socket_path)
        @accept_thread = Thread.new(@server) { |s| accept_loop(s) }
        self
      end

      def stop
        @stopping = true
        @server&.close
        @server = nil
        @accept_thread&.kill
        @accept_thread = nil
        conns, threads = @mutex.synchronize { [ @conns.to_a, @threads.to_a ] }
        conns.each { |c| shutdown(c) }
        deadline = now + @stop_timeout
        threads.each { |t| t.join([ deadline - now, 0 ].max) }
        threads.each { |t| t.kill if t.alive? }
        threads.each { |t| t.join(1) }
        FileUtils.rm_f(@socket_path)
        @log_mutex.synchronize do
          @log&.close
          @log = nil
        end
        self
      end

      private

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def accept_loop(server)
        until server.closed?
          begin
            client = server.accept
          rescue IOError
            break
          rescue SystemCallError => e
            break if server.closed?

            log("ERROR accept: #{e.class}")
            sleep 0.1
            next
          end
          admit(client)
        end
      end

      def admit(client)
        admitted = @mutex.synchronize do
          next :full if @threads.size >= @max_connections

          begin
            @conns << client
            @threads << Thread.new(client) { |c| handle(c) }
            :ok
          rescue ThreadError
            @conns.delete(client)
            :error
          end
        end
        return if admitted == :ok

        log(admitted == :full ? "ERROR over connection cap" : "ERROR thread start failed")
        reject(client, admitted == :full ? 503 : nil)
      end

      def reject(client, code)
        respond(client, code) if code
        client.close
      rescue IOError, SystemCallError
        nil
      end

      def handle(client)
        upstream = nil
        head = read_head(client)
        if head.is_a?(Symbol)
          log("ERROR head #{head == :timeout ? 'timeout' : 'too large'}")
          return respond(client, 400)
        end
        head, rest = head

        line = head.split("\r\n", 2).first.to_s
        if (m = CONNECT_LINE.match(line))
          host = m[1]
          port = m[2].to_i
          return refuse(client, 400, line) unless port.between?(1, 65_535)

          unless allowed?(host, port)
            log("DENY #{host}:#{port}")
            return respond(client, 403)
          end

          log("ALLOW #{host}:#{port}")
          upstream = open_upstream(host, port)
          return respond(client, 502) unless upstream

          @mutex.synchronize { @conns << upstream }
          respond(client, 200)
          upstream.write(rest) unless rest.empty?
          relay(client, upstream)
        elsif line.start_with?("CONNECT") || !OTHER_LINE.match?(line)
          refuse(client, 400, line)
        else
          refuse(client, 405, line)
        end
      rescue IOError, SystemCallError, EOFError
        nil
      rescue StandardError => e
        log("ERROR #{safe("#{e.class}: #{e.message}")}")
      ensure
        @mutex.synchronize do
          @conns.delete(client)
          @conns.delete(upstream)
          @threads.delete(Thread.current)
        end
        [ client, upstream ].compact.each do |s|
          s.close unless s.closed?
        rescue IOError, SystemCallError
          nil
        end
      end

      def read_head(client)
        buf = "".b
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @head_timeout
        loop do
          if (i = buf.index("\r\n\r\n"))
            return :large if i > MAX_HEAD
            return [ buf[0, i], buf[(i + 4)..] ]
          end
          return :large if buf.bytesize >= MAX_HEAD + 4

          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return :timeout if remaining <= 0 || IO.select([ client ], nil, nil, remaining).nil?

          data = client.read_nonblock(MAX_HEAD + 4 - buf.bytesize, exception: false)
          raise EOFError if data.nil?

          buf << data unless data == :wait_readable
        end
      end

      def open_upstream(host, port)
        @connect.call(host, port)
      rescue StandardError => e
        log("ERROR #{safe("connect #{host}:#{port}: #{e.class}: #{e.message}")}")
        nil
      end

      def relay(a, b)
        peers = { a => b, b => a }
        open = [ a, b ]
        until @stopping || open.empty?
          ready = IO.select(open, nil, nil, 0.5)
          next unless ready

          ready[0].each do |src|
            data = src.read_nonblock(16_384, exception: false)
            next if data == :wait_readable

            if data.nil?
              open.delete(src)
              half_close(peers[src])
            else
              peers[src].write(data)
            end
          end
        end
      end

      def half_close(sock)
        sock.shutdown(Socket::SHUT_WR)
      rescue IOError, SystemCallError
        nil
      end

      def refuse(client, code, line)
        log("DENY #{safe(line)}")
        respond(client, code)
      end

      def respond(client, code)
        return client.write(ESTABLISHED) if code == 200

        client.write("HTTP/1.1 #{code} #{STATUS.fetch(code)}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      end

      def shutdown(sock)
        sock.shutdown(:RDWR)
      rescue IOError, SystemCallError
        nil
      end

      def log(text)
        line = "#{Time.now.utc.iso8601(3)} #{text}\n"
        @log_mutex.synchronize do
          next if @log.nil? || @log_full

          if @log_bytes + line.bytesize > @max_log_bytes
            @log_full = true
            line = "#{Time.now.utc.iso8601(3)} ERROR log full\n"
          end
          @log.write(line)
          @log_bytes += line.bytesize
        end
      rescue IOError, SystemCallError
        nil
      end

      def safe(text)
        text.to_s.b.gsub(/[^\x20-\x7e]/n, "?")[0, 300]
      end
    end
  end
end
