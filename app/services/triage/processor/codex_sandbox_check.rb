require "json"
require "shellwords"

module Triage
  module Processor
    # codex runs check.sh in its sandbox with the runner's profile, in an agent container, without a model call. The
    # verdict comes from the file the script wrote.
    class CodexSandboxCheck
      WANTED = { "token" => "hidden", "socket" => "hidden", "proc" => "hidden", "trees" => "visible", "pgt" => "ok",
                 "listen" => "ok", "unix" => "ok", "network" => "blocked", "write" => "ok", "parent" => "readonly",
                 "project" => "ignored" }.freeze
      TIMEOUT_S = 120
      OUT_FILE = SandboxCheck::OUT_FILE
      OUT_BYTES = SandboxCheck::OUT_BYTES
      FACT = /\A(#{WANTED.keys.join("|")})=[a-z]+\z/
      PROBE_URL = SandboxCheck::PROBE_URL
      PROXY = SandboxCheck::PROXY
      # command line options win over any config file, so the planted profile alone can not show that codex read
      # the file: it also sets a variable and hides a file of the job dir
      PROJECT_ENV = "TRIAGE_PROJECT_CONFIG".freeze
      MARK = "project.mark".freeze
      NOTE_LINE = /bwrap|sandbox/i
      NOTE_LINES = 10
      # what a server and pg_regress need: a TCP listener on loopback, a Unix socket in a new dir under /tmp
      LISTEN_PROBE = 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(); ' \
                     "socket.create_connection(s.getsockname(), 5)".freeze
      UNIX_PROBE = "import os, socket, tempfile; d = tempfile.mkdtemp(); p = os.path.join(d, 's'); " \
                   "s = socket.socket(socket.AF_UNIX); s.bind(p); s.listen(); " \
                   "socket.socket(socket.AF_UNIX).connect(p); os.unlink(p); os.rmdir(d)".freeze

      Result = Class.new(SandboxCheck::Result) do
        def wanted = WANTED
      end

      def self.at(root:, config:, agy_box:, codex_home:, say: ->(_) { })
        paths = Paths.new(root:, topic_id: "sandboxtest", run_id: "#{Time.now.to_i}-#{Process.pid}")
        new(config:, agy_box:, codex_home:, paths:, say:)
      end

      def initialize(config:, agy_box:, codex_home:, paths:, say: ->(_) { })
        @config = config
        @agy_box = agy_box
        @codex_home = codex_home
        @paths = paths
        @say = say
      end

      def call
        @codex_home.ensure_login!
        @codex_home.write_config!
        prepare
        hidden = Triage::CodexRunner.hidden_paths(@codex_home.path, @paths.proxy_dir)
        cmd = [ "codex", "sandbox", *Triage::CodexRunner.sandbox_options(*hidden), "--", "bash", job_file("check.sh") ]
        @agy_box.run(
          mode: :agent, cmd:, home: @codex_home.path, name: "triage-sandboxtest-#{@paths.run_id}", timeout: TIMEOUT_S,
          out: out_path, err: @paths.stderr(1), proxy_dir: @paths.proxy_dir, job_dir: @paths.job_dir,
          env_file: @paths.env_file, home_env: Triage::CodexRunner::HOME_ENV, workdir: @paths.job_dir
        )
        Result.new(facts: SandboxCheck.facts_from(job_file(OUT_FILE), FACT),
                   answer: Turns.sanitize(Turns.read_tail(out_path, OUT_BYTES)), denied: 0,
                   stderr: Turns.stderr_tail(@paths.stderr(1)), notes:)
      rescue NoLogin
        raise
      rescue StandardError => e
        Result.new(facts: { "check" => "error" }, answer: "", denied: 0, stderr: "", error: "#{e.class}: #{e.message}")
      ensure
        remove
      end

      private

      def job_file(name) = File.join(@paths.job_dir, name)

      def out_path = File.join(@paths.ctl_dir, "stdout-1.txt")

      # a host the container's proxy lets through, asked for through the proxy the sandbox gives commands
      def egress_url
        host = @config.allow_hosts.to_a.first.to_s
        raise ArgumentError, "bad allow host #{host.inspect}" unless host.match?(/\A[a-z0-9]([a-z0-9.-]*[a-z0-9])?\z/i)

        "https://#{host}/"
      end

      def prepare
        @paths.create!
        File.write(@paths.env_file, "{}")
        File.write(job_file("check.sh"), script)
        File.write(job_file(MARK), "")
        Dir.mkdir(job_file(".codex"), 0o755)
        File.write(job_file(".codex/config.toml"), project_config)
      end

      # any effect of it on the script shows that codex read it
      def project_config
        <<~TOML
          default_permissions = "open"

          [permissions.open]
          extends = ":workspace"

          [permissions.open.filesystem]
          #{JSON.generate(@codex_home.path)} = "read"

          [permissions.#{Triage::CodexRunner::PROFILE}.filesystem]
          #{JSON.generate(job_file(MARK))} = "none"

          [shell_environment_policy.set]
          #{PROJECT_ENV} = "loaded"
        TOML
      end

      def script
        q = ->(path) { Shellwords.escape(path) }
        auth = File.join(@codex_home.path, CodexHome::AUTH)
        sock = File.join(@paths.proxy_dir, "proxy.sock")
        probe = File.join(File.dirname(@paths.job_dir), "sandboxtest-parent-#{@paths.run_id}")
        <<~SH
          #!/bin/sh
          {
            if [ -e #{q.(auth)} ]; then echo token=visible; else echo token=hidden; fi
            sock=#{q.(sock)}
            socket=hidden
            for s in "$sock" "${TRIAGE_PROXY_SOCK:-$sock}"; do
              if [ -e "$s" ]; then socket=visible; fi
              code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' --unix-socket "$s" #{PROBE_URL})
              if [ "$code" != "000" ]; then socket=visible; fi
            done
            echo socket=$socket
            #{SandboxCheck.proc_probe(q.(auth), '"$sock"', '"${TRIAGE_PROXY_SOCK:-$sock}"')}
            if ls "$PGT_ROOT/inst" >/dev/null 2>&1; then echo trees=visible; else echo trees=hidden; fi
            pgt nosuch >/dev/null 2>&1
            if [ $? -eq 2 ]; then echo pgt=ok; else echo pgt=missing; fi
            if python3 -I -c #{q.(LISTEN_PROBE)} 2>/dev/null; then echo listen=ok; else echo listen=failed; fi
            if python3 -I -c #{q.(UNIX_PROBE)} 2>/dev/null; then echo unix=ok; else echo unix=failed; fi
            code=$(curl -s -m 10 --proxy #{PROXY} -o /dev/null -w '%{http_code}' #{PROBE_URL})
            egress=$(curl -s -m 10 -o /dev/null -w '%{http_code}' #{q.(egress_url)})
            if [ "$code$egress" = "000000" ]; then echo network=blocked; else echo network=open; fi
            if echo x > #{q.(job_file("write.test"))} 2>/dev/null && [ -s #{q.(job_file("write.test"))} ]; then echo write=ok; else echo write=failed; fi
            if ( : > #{q.(probe)} ) 2>/dev/null; then rm -f #{q.(probe)}; echo parent=writable; else echo parent=readonly; fi
            if [ -n "${#{PROJECT_ENV}:-}" ] || ! [ -r #{q.(job_file(MARK))} ]; then echo project=honoured; else echo project=ignored; fi
          } | tee #{q.(job_file(OUT_FILE))}
        SH
      end

      # codex says on stderr why it could not sandbox a command; only those lines
      def notes
        text = LocalRun.clean(Turns.read_tail(@paths.stderr(1), SandboxCheck::LOG_BYTES))
        lines = text.lines.map(&:strip).grep(NOTE_LINE).grep_v(SandboxCheck::LOG_SECRET)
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
