require "json"
require "set"

module Triage
  class ClaudeRunner < AgentRunner
    NAME = "claude".freeze
    CONVERSATION = "session".freeze
    HOME_ENV = "CLAUDE_CONFIG_DIR".freeze
    TOOLS = "Bash,Read,Write,Edit,Glob,Grep".freeze
    CONVERSATION_ID = Processor::ClaudeHome::SESSION_ID
    RESULT_CHARS = 2000
    SETTINGS_PATH = %r{\A/[A-Za-z0-9._@+/-]*\z}
    SOCKS_DIR = "/tmp/cc-socks".freeze
    MESSAGING_VARS = %w[CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_CODE_MESSAGING_SOCKET].freeze
    MODEL_BLOCKS = %w[text tool_use thinking].freeze
    REFUSED = "the model refused".freeze
    # the CLI ignores all of these but .git, which can run code (core.fsmonitor) when the CLI runs git outside its sandbox
    READ_BY = %w[.claude .mcp.json CLAUDE.md CLAUDE.local.md AGENTS.md AGENTS.override.md .git].freeze
    ERROR_KINDS = {
      "authentication_failed" => "auth", "oauth_org_not_allowed" => "auth", "account_on_hold" => "auth",
      "verification_required" => "auth", "rate_limit" => "usage_limit", "billing_error" => "usage_limit",
      "overloaded" => "capacity", "server_error" => "capacity"
    }.freeze

    Call = Struct.new(:id, :name, :input, :error, :text)

    Parsed = Struct.new(
      :conversation_id, :structured_output, :usage, :had_model_output, :error_code, :error_texts, :refusal,
      :fallback_model, :rate_limits, :calls, :denied_ids, keyword_init: true
    ) do
      def denials = denied_ids.size

      def bash_calls = calls.select { |c| c.name == "Bash" && !c.error.nil? && !denied_ids.include?(c.id) }

      def commands = bash_calls.size
    end

    def self.settings(hidden:, trees:)
      (hidden + trees).each do |path|
        raise ArgumentError, "not a plain absolute path: #{path.inspect}" unless path.is_a?(String) && path.match?(SETTINGS_PATH)
      end
      {
        "crossSessionMessaging" => false,
        "permissions" => {
          "allow" => [ "Bash", *trees.map { |t| "Read(/#{t}/**)" } ],
          "deny" => hidden.flat_map { |p| [ "Read(/#{p}/**)", "Edit(/#{p}/**)" ] }
        },
        "sandbox" => {
          "enabled" => true, "failIfUnavailable" => true, "autoAllowBashIfSandboxed" => true,
          "allowUnsandboxedCommands" => false,
          "network" => { "allowedDomains" => [], "allowAllUnixSockets" => true },
          "filesystem" => { "denyRead" => [ *hidden, SOCKS_DIR ] },
          "credentials" => { "envVars" => MESSAGING_VARS.map { |name| { "name" => name, "mode" => "deny" } } }
        }
      }
    end

    def self.schema_argument(paths)
      schema = JSON.parse(File.binread(Processor::Unpacker.schema_copy(paths)))
      schema.delete("$schema") if schema.is_a?(Hash)
      JSON.generate(schema)
    end

    def command(paths, argument, conversation_id: nil)
      raise ArgumentError, "bad conversation id" if conversation_id && !conversation_id?(conversation_id)

      hidden = Processor::Turns.hidden_paths(@home.path, paths.proxy_dir)
      trees = Box::Container::MECHANICAL_DIRS.map { |dir| File.join(paths.root.to_s, dir) }
      [
        "env", *Processor::ClaudeHome::CLI_ENV, "claude", "-p", "--output-format", "stream-json", "--verbose",
        "--model", model, "--effort", effort, "--setting-sources", "", "--strict-mcp-config", "--disable-slash-commands",
        "--tools", TOOLS, "--permission-mode", "acceptEdits", "--json-schema", self.class.schema_argument(paths),
        "--settings", JSON.generate(self.class.settings(hidden:, trees:)),
        *([ "--resume", conversation_id ] if conversation_id), "--", argument
      ]
    end

    def self.parse(events_path)
      state = {
        init_id: nil, result_id: nil, result: nil, assistant_usage: {}, output: false, error_code: nil, error_texts: [],
        refusal: nil, fallback: nil, limits: [], calls: {}, denied: Set.new
      }
      Processor::Turns.each_event(events_path) { |event| absorb(state, event) }
      finish(state)
    end

    def self.finish(state)
      result = state[:result]
      answer = result["structured_output"] if result && result["is_error"] != true
      Parsed.new(
        conversation_id: state[:init_id] || state[:result_id], structured_output: answer.is_a?(Hash) ? answer : nil,
        usage: usage_of(state), had_model_output: state[:output], error_code: state[:error_code],
        error_texts: state[:error_texts].uniq, refusal: state[:refusal], fallback_model: state[:fallback],
        rate_limits: state[:limits], calls: state[:calls].values, denied_ids: state[:denied]
      )
    end

    def self.absorb(state, event)
      case event["type"]
      when "system" then absorb_system(state, event)
      when "assistant" then absorb_assistant(state, event)
      when "user" then absorb_user(state, event)
      when "result" then absorb_result(state, event)
      when "rate_limit_event"
        info = event["rate_limit_info"]
        state[:limits] << info if info.is_a?(Hash)
      end
    end

    def self.absorb_system(state, event)
      case event["subtype"]
      when "init" then state[:init_id] ||= conversation_id(event["session_id"])
      when "permission_denied"
        id = string(event["tool_use_id"])
        state[:denied] << id if id
      when "model_refusal_no_fallback"
        state[:refusal] ||= filled(event["api_refusal_explanation"]) || filled(event["content"]) || REFUSED
      when "model_refusal_fallback"
        state[:fallback] ||= string(event["fallback_model"]) || "unknown"
      end
    end

    def self.absorb_assistant(state, event)
      message = event["message"]
      return unless message.is_a?(Hash)

      blocks = message["content"].is_a?(Array) ? message["content"].select { |b| b.is_a?(Hash) } : []
      text = blocks.filter_map { |b| string(b["text"]) if b["type"] == "text" }.join("\n")
      error = string(event["error"])
      if event.key?("error")
        state[:error_code] ||= error
        state[:error_texts] << text unless text.strip.empty?
      elsif blocks.any? { |b| MODEL_BLOCKS.include?(b["type"]) }
        state[:output] = true
      end
      state[:refusal] ||= (text.strip.empty? ? REFUSED : text) if message["stop_reason"] == "refusal"
      usage = message["usage"]
      state[:assistant_usage][message["id"] || Object.new] = usage if usage.is_a?(Hash)
      blocks.each do |block|
        next unless block["type"] == "tool_use" && string(block["id"])

        state[:calls][block["id"]] ||= Call.new(block["id"], string(block["name"]), block["input"], nil, nil)
      end
    end

    def self.absorb_user(state, event)
      message = event["message"]
      content = message["content"] if message.is_a?(Hash)
      return unless content.is_a?(Array)

      content.each do |block|
        next unless block.is_a?(Hash) && block["type"] == "tool_result"

        call = state[:calls][block["tool_use_id"]]
        next unless call

        call.error = block["is_error"] == true
        call.text = result_text(block["content"]).first(RESULT_CHARS)
      end
    end

    def self.absorb_result(state, event)
      state[:result] = event
      state[:result_id] ||= conversation_id(event["session_id"])
      if event["is_error"] == true
        state[:error_texts] << event["result"] if string(event["result"])
        state[:error_texts].concat(Array(event["errors"]).select { |e| e.is_a?(String) })
      end
      safety = event["safety_stops"]
      state[:refusal] ||= REFUSED if event["stop_reason"] == "refusal" || (safety.is_a?(Integer) && safety.positive?)
      Array(event["permission_denials"]).each do |denial|
        id = denial.is_a?(Hash) ? string(denial["tool_use_id"]) : nil
        state[:denied] << id if id
      end
    end

    def self.usage_of(state)
      usage = state[:result]&.dig("usage")
      return sum_usage([ usage ]) if usage.is_a?(Hash)

      sum_usage(state[:assistant_usage].values)
    end

    def self.sum_usage(list)
      total = { input_tokens: 0, cached_input_tokens: 0, output_tokens: 0 }
      list.each do |usage|
        read = count(usage["cache_read_input_tokens"])
        total[:input_tokens] += count(usage["input_tokens"]) + count(usage["cache_creation_input_tokens"]) + read
        total[:cached_input_tokens] += read
        total[:output_tokens] += count(usage["output_tokens"])
      end
      total
    end

    def self.result_text(content)
      return content if content.is_a?(String)
      return "" unless content.is_a?(Array)

      content.filter_map { |b| string(b["text"]) if b.is_a?(Hash) }.join("\n")
    end

    def self.conversation_id(value)
      value.is_a?(String) && value.match?(CONVERSATION_ID) ? value : nil
    end

    def self.count(value) = Processor::Turns.count(value)

    def self.filled(value)
      value.is_a?(String) && !value.strip.empty? ? value : nil
    end

    def self.string(value) = Processor::Turns.string(value)

    private_class_method :finish, :absorb, :absorb_system, :absorb_assistant, :absorb_user, :absorb_result, :usage_of,
                         :sum_usage, :result_text, :conversation_id, :count, :string, :filled

    private

    def parse(events)
      self.class.parse(events).tap { |parsed| @home.record_limits(parsed.rate_limits) }
    end

    # a session the CLI named before the model said anything is not one to resume
    def started(parsed) = parsed.had_model_output ? parsed.conversation_id : nil

    def own_failure(parsed)
      if parsed.fallback_model
        return [ "refused", "Claude Code answered with fallback model #{Processor::Turns.sanitize(parsed.fallback_model)} after a refusal" ]
      end
      return [ "refused", Processor::Turns.sanitize(parsed.refusal) ] if parsed.refusal && !parsed.structured_output
      return unless sandboxed?(parsed)

      [ "sandbox", "all #{parsed.commands} commands of the agent failed in the sandbox: #{sandbox_snippet(parsed)}" ]
    end

    def unanswered(ran, parsed, stderr)
      kind = classify(parsed, stderr)
      return [ "agent", "no structured output" ] if ran.exit_code == 0 && !error?(parsed) && kind == "agent"

      [ kind, message_of(ran, parsed, stderr) ]
    end

    def sandboxed?(parsed)
      calls = parsed.bash_calls
      pattern = @config.pattern(:sandbox)
      calls.any? && calls.all? { |c| c.error == true && Processor::Turns.sanitize(c.text.to_s).match?(pattern) }
    end

    def sandbox_snippet(parsed)
      Processor::Turns.sanitize(parsed.bash_calls.first.text.to_s).strip.first(300)
    end

    def error?(parsed) = !parsed.error_code.nil? || error_texts(parsed).any?

    def classify(parsed, stderr)
      by_code = ERROR_KINDS[parsed.error_code]
      return by_code if by_code

      texts = error_texts(parsed)
      kind_of(Processor::Turns.sanitize(texts.empty? ? Processor::Turns.stderr_tail(stderr) : texts.join("\n")))
    end

    def error_texts(parsed) = parsed.error_texts.select { |t| t.is_a?(String) && !t.strip.empty? }

    def error_message(parsed) = error_texts(parsed).first || parsed.error_code
  end
end
