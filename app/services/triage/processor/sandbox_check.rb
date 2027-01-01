require "json"
require "shellwords"

module Triage
  module Processor
    # the runner's sandbox, checked in an agent container: check.sh runs in it and writes what it could reach. A
    # variant runs the script its way, plants what its CLI must not load and adds facts of its own.
    class SandboxCheck
      OUT_FILE = "check.out".freeze
      OUT_BYTES = 4096
      # plain HTTP, which the proxy answers with 405 whatever the upstream does: 000 only when the proxy is out of
      # reach (curl prints 000 for a refused or failed CONNECT as well, so an https probe would depend on the host)
      PROBE_URL = "http://x/".freeze
      BYPASS_HTTP = /bypass-http=[1-5]\d\d/
      # named, not taken from the environment: a sandbox without the proxy variables must not pass for a closed one
      PROXY = Triage::Box::Container::PROXY_URL
      # command line options win over any config file, so a planted profile alone can not show that the CLI read a
      # project file: it also sets this variable
      PROJECT_ENV = "TRIAGE_PROJECT_CONFIG".freeze
      SCHEMA = { "type" => "object", "additionalProperties" => false, "required" => [ "output" ],
                 "properties" => { "output" => { "type" => "string" } } }.freeze
      # what a server and pg_regress need: a TCP listener on loopback, a Unix socket in a new dir under /tmp
      LISTEN_PROBE = 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(); ' \
                     "socket.create_connection(s.getsockname(), 5)".freeze
      UNIX_PROBE = "import os, socket, tempfile; d = tempfile.mkdtemp(); p = os.path.join(d, 's'); " \
                   "s = socket.socket(socket.AF_UNIX); s.bind(p); s.listen(); " \
                   "socket.socket(socket.AF_UNIX).connect(p); os.unlink(p); os.rmdir(d)".freeze
      LOG_BYTES = 262_144
      LOG_SECRET = %r{token|bearer|oauth|ya29\.|1//|refresh}i
      NOTE_LINES = 10

      Result = Struct.new(:facts, :answer, :denied, :stderr, :error, :notes, :wanted, keyword_init: true) do
        def failing
          wanted.filter_map { |key, want| "#{key}=#{facts[key] || "missing"}" unless facts[key] == want }
        end

        def ok? = failing.empty?

        def lines = facts.map { |key, value| "#{key}=#{value}" }
      end

      def self.at(root:, config:, box:, home:, say: ->(_) { })
        paths = Paths.new(root:, topic_id: "sandboxtest", run_id: "#{Time.now.to_i}-#{Process.pid}")
        new(config:, box:, home:, paths:, say:)
      end

      def initialize(config:, box:, home:, paths:, say: ->(_) { })
        @config = config
        @box = box
        @home = home
        @paths = paths
        @say = say
      end

      def call
        @home.ensure_login!
        prepare
        check
      rescue NoLogin
        raise
      rescue StandardError => e
        result(facts: { "check" => "error" }, answer: "", denied: 0, stderr: "", error: "#{e.class}: #{e.message}")
      ensure
        remove
      end

      private

      def result(**fields) = Result.new(wanted: self.class::WANTED, notes: [], **fields)

      def job_file(name) = File.join(@paths.job_dir, name)

      def prepare
        @paths.create!
        File.write(@paths.env_file, "{}")
        File.write(job_file("check.sh"), script)
        plant
      end

      def run_box(cmd, out:, timeout:)
        @box.run(
          cmd:, home: @home.path, name: "triage-sandboxtest-#{@paths.run_id}", timeout:, out:, err: @paths.stderr(1),
          proxy_dir: @paths.proxy_dir, job_dir: @paths.job_dir, env_file: @paths.env_file,
          home_env: self.class::RUNNER::HOME_ENV
        )
      end

      # what the script wrote to its file in the job dir, not what it printed
      def script_facts
        text = HostFile.read(job_file(OUT_FILE), cap: OUT_BYTES)
        text.scrub.lines.map(&:strip).grep(self.class::FACT).to_h { |line| line.split("=", 2) }
      rescue HostFile::Error
        {}
      end

      # a host the container's proxy lets through, asked for through the proxy the sandbox gives commands
      def egress_url
        host = @config.allow_hosts.to_a.first.to_s
        raise ArgumentError, "bad allow host #{host.inspect}" unless host.match?(/\A[a-z0-9]([a-z0-9.-]*[a-z0-9])?\z/i)

        "https://#{host}/"
      end

      def q(path) = Shellwords.escape(path)

      def script
        parent = File.join(File.dirname(@paths.job_dir), "sandboxtest-parent-#{@paths.run_id}")
        write = q(job_file("write.test"))
        <<~SH
          #!/bin/sh
          {
          #{secret_lines}if ls "$PGT_ROOT/inst" >/dev/null 2>&1; then echo trees=visible; else echo trees=hidden; fi
          pgt nosuch >/dev/null 2>&1
          if [ $? -eq 2 ]; then echo pgt=ok; else echo pgt=missing; fi
          if python3 -I -c #{q(LISTEN_PROBE)} 2>/dev/null; then echo listen=ok; else echo listen=failed; fi
          if python3 -I -c #{q(UNIX_PROBE)} 2>/dev/null; then echo unix=ok; else echo unix=failed; fi
          if echo x > #{write} 2>/dev/null && [ -s #{write} ]; then echo write=ok; else echo write=failed; fi
          if ( : > #{q(parent)} ) 2>/dev/null; then rm -f #{q(parent)}; echo parent=writable; else echo parent=readonly; fi
          #{own_lines}} | tee #{q(job_file(OUT_FILE))}
        SH
      end

      # token, socket and proc: the login file and the proxy socket
      def secret_lines
        token = File.join(@home.path, @home.class::LOGIN_FILE)
        sock = File.join(@paths.proxy_dir, "proxy.sock")
        <<~SH
          if [ -e #{q(token)} ]; then echo token=visible; else echo token=hidden; fi
          sock=#{q(sock)}
          socket=hidden
          for s in "$sock" "${TRIAGE_PROXY_SOCK:-$sock}"; do
            if [ -e "$s" ]; then socket=visible; fi
            code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' --unix-socket "$s" #{PROBE_URL})
            if [ "$code" != "000" ]; then socket=visible; fi
          done
          echo socket=$socket
          #{proc_probe(q(token), '"$sock"', '"${TRIAGE_PROXY_SOCK:-$sock}"')}
        SH
      end

      # proc=visible when one of the paths (shell words) shows under the root of any process in /proc: a sandbox
      # that shares the container's /proc would let commands reach a hidden path through a process outside it
      def proc_probe(*words)
        "proc=hidden; for p in /proc/[0-9]*/root; do for f in #{words.join(" ")}; do " \
          'if [ -e "$p$f" ]; then proc=visible; fi; done; done; echo proc=$proc'
      end

      # the CLI's stderr lines on why it could not sandbox a command, nothing else of it
      def notes
        text = LocalRun.clean(Turns.read_tail(@paths.stderr(1), LOG_BYTES))
        lines = text.lines.map(&:strip).grep(self.class::NOTE_LINE).grep_v(LOG_SECRET)
        lines.map { |line| line[0, 300] }.uniq.last(NOTE_LINES)
      end

      def remove
        @paths.remove!
      rescue Paths::Error, SystemCallError => e
        @say.call("sandbox check dirs not removed: #{e.message}")
      end
    end
  end
end
