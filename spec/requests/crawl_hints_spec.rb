require "rails_helper"

RSpec.describe "Crawl hints", type: :request do
  let(:tag) { response.headers["X-Robots-Tag"] }

  it "marks a filtered page noindex, nofollow" do
    get "/dashboard/bugs?state=open"
    expect(tag).to eq("noindex, nofollow")
  end

  it "marks a plain macro page nofollow" do
    get "/dashboard/bugs"
    expect(tag).to eq("nofollow")
  end

  it "leaves the home page alone" do
    get "/"
    expect(tag).to be_nil
  end

  it "ignores paging params" do
    get "/?cursor=x"
    expect(tag).to be_nil
  end

  it "marks calendar pages nofollow but not the profile" do
    person = create(:person)
    al = create(:alias, :with_sent_messages, person: person, email: "crawl@example.com")
    person.update!(default_alias_id: al.id)

    get person_monthly_activity_path(email: al.email, year: 2024, month: 1)
    expect(tag).to eq("nofollow")

    get person_path(al.email)
    expect(response.headers["X-Robots-Tag"]).to be_nil
  end
end
