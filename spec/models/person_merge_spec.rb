# frozen_string_literal: true

require 'rails_helper'

RSpec.describe PersonMerge do
  it "survives the target person being deleted" do
    target = create(:person)
    merge = create(:person_merge, target_person_id: target.id)

    target.destroy!

    expect(merge.reload.target_name).to eq("Kept Name")
    expect(merge.target_person).to be_nil
  end
end
