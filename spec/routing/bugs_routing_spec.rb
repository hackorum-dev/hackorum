require "rails_helper"

RSpec.describe "bugs routing", type: :routing do
  it "lives under dashboard" do
    expect(bugs_path).to eq("/dashboard/bugs")
    expect(changes_bugs_path).to eq("/dashboard/bugs/changes")
    expect(random_bugs_path).to eq("/dashboard/bugs/random")
  end

  it "routes to the controller" do
    expect(get: "/dashboard/bugs").to route_to("bugs#index")
    expect(get: "/dashboard/bugs/changes").to route_to("bugs#changes")
  end
end
