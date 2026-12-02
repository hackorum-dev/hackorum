require "rails_helper"

RSpec.describe "Triage agent prompt" do
  let(:prompt) { Triage::BundleWriter::PROMPT_PATH.read }
  let(:schema) { JSON.parse(Triage::BundleWriter::SCHEMA_PATH.read) }
  let(:pgt) { Rails.root.join("triage/pgt") }
  let(:manifest_py) { pgt.join("manifest.py").read }

  def target?(token) = token.match?(%r{\A(?:\d+|master|custom:\d+)(?:/(?:debug|release))?\z})

  def collect(node, key)
    case node
    when Hash then node.flat_map { |k, v| (k == key ? yield(v) : []) + collect(v, key) { |x| yield(x) } }
    when Array then node.flat_map { |v| collect(v, key) { |x| yield(x) } }
    else []
    end
  end

  def python_set(name)
    manifest_py[/^#{name} = [{(](.*?)[})]/m, 1].scan(/"(\w+)"/).flatten
  end

  def code_spans
    fenced = prompt.scan(/^```.*?^```/m)
    fenced + prompt.gsub(/^```.*?^```/m, "").scan(/`[^`\n]+`/)
  end

  def sentences
    prompt.gsub(/^```.*?^```/m, "").lines.flat_map do |line|
      spans = []
      masked = line.gsub(/`[^`\n]+`/) { |span| "`#{(spans << span).size - 1}`" }
      masked.split(/(?<=\.)\s+/).map { |part| part.gsub(/`(\d+)`/) { spans[Regexp.last_match(1).to_i] } }
    end
  end

  def pgt_calls
    code_spans.flat_map { |c| c.scan(%r{(?<![\w/.-])pgt\s+([^\s`"')]+)(?:\s+([^\s`"')]+))?}) }
  end

  def manifest_items
    section = prompt[/^```json\n.*?^```\n(.*?)^#/m, 1].to_s
    top = nil
    section.lines.each_with_object(Hash.new { |h, k| h[k] = [] }) do |line, items|
      if (key = line[/\A- `(\w+)`/, 1])
        top = key
        items[:top] << key
      elsif (key = line[/\A {2}- `(\w+)`/, 1])
        items[top] << key
      end
    end
  end

  it "has each placeholder once near the top, the title indented on a line of its own" do
    expect(prompt.scan(/\{\{[^}]*\}\}/)).to contain_exactly("{{topic_id}}", "{{title}}")
    expect(prompt.scan("{{").size).to eq(2)
    expect(prompt.lines.first(10).join).to include("{{topic_id}}").and include("{{title}}")
    expect(prompt.lines).to include("    {{title}}\n")
  end

  it "is ASCII and at most 262 lines" do
    expect(prompt).to be_ascii_only
    expect(prompt.lines.size).to be <= 262
  end

  it "describes the sandbox of the claude runner" do
    expect(prompt).to include("dangerouslyDisableSandbox", "`$TMPDIR`")
    expect(prompt).to include("File tools (Read, Write, Edit, Grep, Glob) work in this job directory and read the trees")
  end

  it "replaces the stand-in text" do
    expect(prompt).not_to include("The instructions for the agent are written by the processor plan")
  end

  it "offers no API and no network to the agent" do
    expect(prompt).not_to include("<api>", "`api`", "curl", "http://", "guide.md", "messages/lookup")
    expect(prompt).to include("There is no network and no API", '`cd "$PGT_JOB"`', "absolute paths")
  end

  it "names every enum value and every key of the result schema" do
    values = collect(schema, "enum") { |v| v }.uniq
    keys = collect(schema, "properties", &:keys).uniq
    expect(values).not_to be_empty
    expect((values + keys).reject { |v| prompt.include?("`#{v}`") }).to be_empty
  end

  it "names the files and terms of the job" do
    terms = %w[multi_report reused_from same_as not_applicable env.json candidates.json candidate_commits.json
               branches.git topic.json links.json messages/ attachments/ previous/ result.schema.json test.json debug.patch]
    expect(terms.reject { |t| prompt.include?("`#{t}") }).to be_empty
    expect(prompt).to include("`pgt matrix").and include("`pgt points").and include("`pgt build")
  end

  it "names only pgt commands and server actions that exist, and all of them" do
    commands = pgt.glob("*.py").flat_map { |f| f.read.scan(/@cli\.command\("([\w-]+)"\)/).flatten }
    actions = pgt.join("server.py").read[/usage: pgt <target> ([a-z|]+)/, 1].split("|")
    calls = pgt_calls
    expect(calls).not_to be_empty
    calls.each do |first, second|
      if target?(first)
        expect(actions).to include(second)
      else
        expect(commands).to include(first)
      end
    end
    used_commands = calls.map(&:first)
    used_actions = calls.select { |first, _| target?(first) }.map(&:last)
    expect(%w[test matrix pack build bisect points stopall] - used_commands).to be_empty
    expect(%w[start stop psql env src bin log] - used_actions).to be_empty
  end

  it "names only flags the pgt commands take" do
    files = { "build" => "custom.py", "points" => "bisect.py", "bisect" => "bisect.py", "test" => "runner.py",
              "matrix" => "matrix.py", "pack" => "pack.py" }
    used = code_spans.flat_map do |span|
      span.scan(%r{(?<![\w/.-])pgt\s+(\S+)((?:(?!\bpgt\s)[^)])*)}).flat_map do |command, rest|
        rest.scan(/(?<![\w-])--[a-z][a-z-]*/).map { |flag| [ command, flag ] }
      end
    end
    expect(used.map(&:last)).to include("--base", "--why", "--commit", "--find", "--module")
    used.uniq.each do |command, flag|
      expect(files).to have_key(command)
      expect(pgt.join(files[command]).read).to include("\"#{flag}\"")
    end

    loose = sentences.flat_map do |sentence|
      spans = sentence.scan(/`[^`\n]+`/)
      named = spans.flat_map { |s| s.scan(%r{(?<![\w/.-])pgt\s+([a-z]+)}).flatten } & files.keys
      spans.filter_map { |s| s[/\A`(--[a-z][a-z-]*)/, 1] }.map { |flag| [ flag, named ] }
    end
    expect(loose).not_to be_empty
    unknown = loose.reject { |flag, named| named.any? { |c| pgt.join(files[c]).read.include?("\"#{flag}\"") } }
    expect(unknown).to be_empty
  end

  it "names only manifest keys pgt knows, and all of them" do
    top, needs, opts = python_set("TOP_KEYS"), python_set("NEEDS_KEYS"), python_set("OPTS_KEYS")
    outcomes = python_set("OUTCOMES")
    expect([ top, needs, opts, outcomes ]).to all(be_present)

    items = manifest_items
    expect(items[:top]).not_to be_empty
    expect(items[:top] - top).to be_empty
    expect(items["needs"] - needs).to be_empty
    expect(items["opts"] - opts).to be_empty
    expect((top + needs + opts).reject { |k| prompt.include?("`#{k}`") }).to be_empty

    example = JSON.parse(prompt[/^```json\n(.*?)^```/m, 1])
    expect(example.keys - top).to be_empty
    expect(example.fetch("needs", {}).keys - needs).to be_empty
    expect(example.fetch("opts", {}).keys - opts).to be_empty
    expect(example["expected"].keys).to all(match(%r{\A[A-Za-z0-9_.]+/(debug|release)\z}))
    expect(example["expected"].values - outcomes).to be_empty
  end

  it "names the limits of env.json and the note size" do
    limits = YAML.safe_load_file(Rails.root.join("config/triage/processor.yml"))["limits"].keys
    expect(limits.reject { |k| prompt.include?("`limits.#{k}`") }).to be_empty
    expect(prompt).to include("#{Triage::BotNote::MAX_TEXT} characters")
  end
end
