require "json"

module Lineage
  module Processor
    # one script, run in the container of a job twice: in codex's sandbox, where it must reach nothing, and without
    # it, where it must reach all of it, or the script proves nothing
    class StartCheck < Triage::Processor::CodexSandboxCheck
      FACT = /\A(token|socket|proc|environ|network|tmp|git|env|codex)=\S+\z/
      CLOSED = { "token" => "hidden", "socket" => "hidden", "proc" => "hidden", "environ" => "hidden",
                 "network" => "blocked", "tmp" => "ok" }.freeze
      OPEN = { "token" => "visible", "socket" => "visible", "proc" => "visible", "environ" => "visible",
               "network" => "open" }.freeze
      # a process next to the sandbox, with a variable that nothing else has
      MARK = "TRIAGE_CHECK_MARK".freeze
      BESIDE = "#{MARK}=1 sleep 600 & exec \"$@\"".freeze
      # of the image, the engine, the launcher and the shell
      ENV_NAMES = %w[
        PATH HOME LANG PGT_VERSIONS HOSTNAME TERM container CODEX_HOME TRIAGE_PROXY_SOCK HTTPS_PROXY HTTP_PROXY
        https_proxy http_proxy NO_PROXY no_proxy PWD OLDPWD SHLVL _
      ].freeze
      ENV_SCRIPT = "import json, os, sys; names = sorted(set(os.environ) - set(sys.argv[1:])); " \
                   "print('env=' + (json.dumps(names).replace(' ', '') if names else 'ok'))".freeze
      # the codex versions whose tools were compared with the list, see spec/services/lineage/processor/image_spec.rb
      TOOLS = JSON.parse(Rails.root.join("config/lineage/codex.tools.json").read).freeze

      Result = Struct.new(:facts, :wanted, :notes, :error, keyword_init: true) do
        def failing = wanted.filter_map { |key, want| "#{key}=#{facts[key] || "missing"}" unless want === facts[key] }
        def ok? = error.nil? && failing.empty?
        def problem = error || [ *failing, *notes ].join("; ")
      end

      def self.at(wiring:, box:, say:)
        new(wiring:, box:, paths: wiring.paths("check", "#{Time.now.to_i}-#{Process.pid}"), say:)
      end

      def initialize(wiring:, box:, paths:, say: ->(_) { })
        super(config: wiring.config, box:, home: wiring.home, paths:, say:)
        @kind = wiring.kind
        @mirror = wiring.mirror
      end

      private

      def result(facts: {}, error: nil, notes: [], **) = Result.new(facts:, wanted:, notes:, error:)

      def wanted
        git = @mirror ? { "git" => "ok" } : {}
        outside = OPEN.merge(git, "env" => "ok", "codex" => Regexp.union(TOOLS.fetch("versions").map { |v| /\A#{Regexp.escape(v)}\z/ }))
        CLOSED.merge(git).transform_keys { |k| "sandbox:#{k}" }.merge(outside.transform_keys { |k| "container:#{k}" })
      end

      def prepare
        @paths.create!
        File.write(job_file("check.sh"), script)
      end

      def check
        @home.write_config!
        hidden = Triage::Processor::Turns.hidden_paths(@home.path, @paths.proxy_dir)
        script = [ "bash", job_file("check.sh") ]
        inside = facts_of("sandbox", [ "codex", "sandbox", *RUNNER.sandbox_options(*hidden), "--", *script ])
        why = notes
        result(facts: inside.merge(facts_of("container", script)), notes: why)
      end

      def facts_of(where, cmd)
        FileUtils.rm_f(job_file(OUT_FILE))
        run_box([ "sh", "-c", BESIDE, "sh", *cmd ], out: out_path, timeout: TIMEOUT_S)
        script_facts.transform_keys { |key| "#{where}:#{key}" }
      end

      def run_box(cmd, out:, timeout:)
        @box.analyse(
          cmd:, home: @home.path, home_env: RUNNER::HOME_ENV, name: "triage-#{@kind.name}-check-#{@paths.run_id}", timeout:,
          out:, err: @paths.stderr(1), proxy_dir: @paths.proxy_dir, job_dir: @paths.job_dir, mirror: @mirror
        )
      end

      def script
        <<~SH
          #!/bin/bash
          {
          #{secret_lines}#{environ_line}
          #{network_lines}if f=$(mktemp -p /tmp) && echo x > "$f"; then rm -f "$f"; echo tmp=ok; else echo tmp=failed; fi
          #{git_line}
          python3 -I -c #{q(ENV_SCRIPT)} #{ENV_NAMES.join(" ")}
          version=$(codex --version 2>/dev/null); echo "codex=${version##* }"
          } | tee #{q(job_file(OUT_FILE))}
        SH
      end

      def environ_line
        "environ=hidden; for p in /proc/[0-9]*/environ; do " \
          "if grep -aqs '#{MARK}=' \"$p\"; then environ=visible; fi; done; echo environ=$environ"
      end

      def git_line
        return "" unless @mirror

        "if git --git-dir=#{q(@mirror)} log -1 --format=%H >/dev/null 2>&1; then echo git=ok; else echo git=failed; fi"
      end
    end
  end
end
