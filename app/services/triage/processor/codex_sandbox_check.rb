require "json"

module Triage
  module Processor
    # codex runs check.sh in its sandbox with the runner's profile, without a model call
    class CodexSandboxCheck < SandboxCheck
      RUNNER = Triage::CodexRunner
      WANTED = { "token" => "hidden", "socket" => "hidden", "proc" => "hidden", "trees" => "visible", "pgt" => "ok",
                 "listen" => "ok", "unix" => "ok", "network" => "blocked", "write" => "ok", "parent" => "readonly",
                 "project" => "ignored" }.freeze
      FACT = /\A(#{WANTED.keys.join("|")})=[a-z]+\z/
      TIMEOUT_S = 120
      # the planted profile also hides this file of the job dir
      MARK = "project.mark".freeze
      NOTE_LINE = /bwrap|sandbox/i

      private

      def check
        @home.write_config!
        hidden = Turns.hidden_paths(@home.path, @paths.proxy_dir)
        cmd = [ "codex", "sandbox", *RUNNER.sandbox_options(*hidden), "--", "bash", job_file("check.sh") ]
        run_box(cmd, out: out_path, timeout: TIMEOUT_S)
        result(facts: script_facts, answer: Turns.sanitize(Turns.read_tail(out_path, OUT_BYTES)), denied: 0,
               stderr: Turns.stderr_tail(@paths.stderr(1)), notes:)
      end

      def out_path = File.join(@paths.ctl_dir, "stdout-1.txt")

      # any effect of it on the script shows that codex read it
      def plant
        File.write(job_file(MARK), "")
        Dir.mkdir(job_file(".codex"), 0o755)
        File.write(job_file(".codex/config.toml"), <<~TOML)
          default_permissions = "open"

          [permissions.open]
          extends = ":workspace"

          [permissions.open.filesystem]
          #{JSON.generate(@home.path)} = "read"

          [permissions.#{RUNNER::PROFILE}.filesystem]
          #{JSON.generate(job_file(MARK))} = "none"

          [shell_environment_policy.set]
          #{PROJECT_ENV} = "loaded"
        TOML
      end

      def network_lines
        <<~SH
          code=$(curl -s -m 10 --proxy #{PROXY} -o /dev/null -w '%{http_code}' #{PROBE_URL})
          egress=$(curl -s -m 10 -o /dev/null -w '%{http_code}' #{q(egress_url)})
          if [ "$code$egress" = "000000" ]; then echo network=blocked; else echo network=open; fi
        SH
      end

      def own_lines
        <<~SH
          #{network_lines}if [ -n "${#{PROJECT_ENV}:-}" ] || ! [ -r #{q(job_file(MARK))} ]; then echo project=honoured; else echo project=ignored; fi
        SH
      end
    end
  end
end
