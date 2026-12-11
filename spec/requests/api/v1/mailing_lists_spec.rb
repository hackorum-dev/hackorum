require "rails_helper"

RSpec.describe "API v1 /mailing_lists", type: :request do
  it "lists every list by display name without a token" do
    create(:mailing_list, identifier: "pgsql-hackers", display_name: "pgsql-hackers")
    create(:mailing_list, identifier: "pgsql-bugs", display_name: "pgsql-bugs", hidden_by_default: true,
           description: "Bug reports", post_address: "post@example.org", alternate_emails: [ "alt@example.org" ])

    get "/api/v1/mailing_lists"

    expect(response).to have_http_status(:ok)
    expect(response.headers["RateLimit-Limit"]).to be_present
    expect(body["next_cursor"]).to be_nil
    expect(data).to eq([
      { "identifier" => "pgsql-bugs", "display_name" => "pgsql-bugs", "hidden_by_default" => true },
      { "identifier" => "pgsql-hackers", "display_name" => "pgsql-hackers", "hidden_by_default" => false }
    ])
  end

  it "runs the same queries for one row and for three" do
    create(:mailing_list)

    expect_constant_queries("/api/v1/mailing_lists") { create_list(:mailing_list, 2) }
    expect(data.size).to eq(3)
  end
end
