require "rails_helper"
require "tmpdir"

RSpec.describe "agy structured output", if: ENV["AGY_SMOKE"] == "1" do
  it "returns nulls for the nullable values" do
    schema = Rails.root.join("config/triage/result.schema.json").to_s
    prompt = "Answer only with the structured result. Verdict multi_report, three made-up findings " \
             "(short strings), a short summary, empty arrays, false booleans, empty strings where text is required, " \
             "and null for repro, test, impact and introduced_by. Do not use any tools."

    out = Dir.mktmpdir("agy-smoke") do |dir|
      reader, writer = IO.pipe
      pid = Process.spawn(
        "agy", "-p", prompt, "--model", "claude-opus-5-5-low", "--output-format", "json",
        "--json-schema", schema, "--dangerously-skip-permissions", "--print-timeout", "120s",
        in: File::NULL, out: writer, err: File::NULL, chdir: dir
      )
      writer.close
      stdout = reader.read
      Process.wait(pid)
      JSON.parse(stdout)
    end

    expect(out["status"]).to eq("SUCCESS")
    data = out["structured_output"]
    expect(Triage::Ingestor::SCHEMA.valid?(data)).to be(true)
    expect(data.values_at("repro", "test", "impact", "introduced_by")).to eq([ nil, nil, nil, nil ])
  end
end
