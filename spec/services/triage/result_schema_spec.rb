require "rails_helper"

RSpec.describe "Triage result schema" do
  let(:schema) { JSON.parse(Rails.root.join("config/triage/result.schema.json").read) }

  def type_values(node)
    case node
    when Hash then node.flat_map { |k, v| (k == "type" ? [ v ] : []) + type_values(v) }
    when Array then node.flat_map { |v| type_values(v) }
    else []
    end
  end

  it "has no type arrays" do
    expect(type_values(schema).grep(Array)).to be_empty
  end

  it "root is an object schema" do
    expect(schema["type"]).to eq("object")
  end

  it "accepts null for repro, test, impact, introduced_by and test.reused_from" do
    validator = Triage::Ingestor::SCHEMA
    expect(validator.valid?(triage_result("repro" => nil, "test" => nil, "impact" => nil, "introduced_by" => nil))).to be(true)
    expect(validator.valid?(triage_result("test" => { "reused_from" => nil }))).to be(true)
    expect(validator.valid?(triage_result("test" => { "reused_from" => 5 }))).to be(true)
  end

  it "rejects a string for impact" do
    expect(Triage::Ingestor::SCHEMA.valid?(triage_result("impact" => "high"))).to be(false)
  end

  it "rejects a string for test.reused_from" do
    expect(Triage::Ingestor::SCHEMA.valid?(triage_result("test" => { "reused_from" => "5" }))).to be(false)
  end
end
