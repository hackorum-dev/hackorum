require "rails_helper"

RSpec.describe OpenapiHelper, type: :request, openapi: true do
  let(:object) { { "type" => "object", "additionalProperties" => false, "required" => [ "id" ], "properties" => { "id" => { "type" => "integer" } } } }
  let(:error) { { "type" => "object", "additionalProperties" => false, "required" => [ "error" ], "properties" => { "error" => { "type" => "object" } } } }
  let(:ok) { { "description" => "ok", "content" => { "application/json" => { "schema" => { "$ref" => "#/components/schemas/Thing" } } } } }
  let(:failed) { { "description" => "no", "content" => { "application/json" => { "schema" => { "$ref" => "#/components/schemas/Error" } } } } }
  let(:document) do
    {
      "openapi" => "3.1.0", "info" => { "title" => "t", "version" => "1" },
      "paths" => { "/me" => { "get" => { "responses" => { "401" => failed } } }, "/openapi.json" => { "get" => { "responses" => { "200" => ok } } } },
      "components" => { "schemas" => { "Thing" => object, "Error" => error } }
    }
  end
  let(:fake) { OpenapiHelper::Contract.new(document) }

  attr_writer :openapi_contract

  def openapi_contract
    @openapi_contract || super
  end

  it "fails on a response that does not match, and records the ones that do" do
    self.openapi_contract = fake

    get "/api/v1/me"
    expect(fake.validated).to eq(Set[[ "/me", "get", 401 ]])
    expect { get "/api/v1/openapi.json" }.to raise_error(RSpec::Expectations::ExpectationNotMetError, %r{GET /api/v1/openapi.json -> 200.*required}m)
  end

  it "has lints that find what they look for" do
    expect(fake.lint).to eq([])

    document["paths"]["/me"]["get"]["responses"][401] = failed
    document["paths"]["/me"]["post"] = { "responses" => { "200" => ok }, "security" => [ { "cookie" => [] } ] }
    object.delete("additionalProperties")
    object["properties"]["name"] = { "$ref" => "#/components/schemas/Nope" }
    object["required"] << "gone"

    expect(fake.lint.join("\n")).to include(
      "401 (Integer)", "Thing has properties but no additionalProperties", "requires gone", "Nope does not resolve",
      "security scheme cookie", "must document its request body", "Thing: name not in required"
    )
    expect(fake.lint("#/components/schemas/Thing" => %w[name]).join).not_to include("not in required")
  end
end
