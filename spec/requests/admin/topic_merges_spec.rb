require "rails_helper"

RSpec.describe "Admin::TopicMerges", type: :request do
  let(:admin) { create(:user, admin: true) }
  let(:source) { create(:topic, :with_messages) }
  let(:target) { create(:topic, :with_messages) }

  before { sign_in_as(admin) }

  it "confirms through Turbo, which disables the button while the merge runs" do
    post preview_admin_topic_merge_path(source), params: { target_topic_id: target.id }

    expect(response).to have_http_status(:ok)
    form = Nokogiri::HTML(response.body).at_css("form.merge-form")
    expect(form["data-turbo-confirm"]).to be_present
    expect(form["data-turbo"]).to be_nil
  end

  it "merges and redirects to the target" do
    post admin_topic_merge_path(source), params: { target_topic_id: target.id }

    expect(response).to redirect_to(topic_path(target))
    expect(flash[:notice]).to include("3 messages moved")
    expect(source.reload.merged_into_topic_id).to eq(target.id)
  end

  it "sends a repeated submit back with a message" do
    post admin_topic_merge_path(source), params: { target_topic_id: target.id }
    post admin_topic_merge_path(source), params: { target_topic_id: target.id }

    expect(response).to redirect_to(new_admin_topic_merge_path(source))
    expect(flash[:alert]).to include("already been merged")
  end
end
