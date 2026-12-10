require "rails_helper"
require "rake"

RSpec.describe "feature_groups:apply" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
  end

  let(:task) { Rake::Task["feature_groups:apply"] }

  before { task.reenable }

  it "applies one file and prints counts per outcome" do
    Dir.mktmpdir do |dir|
      file = File.join(dir, "areas.json")
      File.write(file, { kind: "areas", entries: [ { name: "A", summary: "s", category: "C" }, { name: "B", summary: "s", category: "C" } ] }.to_json)
      expect { task.invoke(file) }.to output("areas.json: created 2\n").to_stdout
      task.reenable
      expect { task.invoke(file) }.to output("areas.json: unchanged 2\n").to_stdout
    end
  end

  it "prints entries that were not applied" do
    Dir.mktmpdir do |dir|
      file = File.join(dir, "groups.json")
      create(:feature_group, name: "A", area: true)
      topic = create(:topic)
      create(:feature_group_topic, topic:, feature_group: create(:feature_group, name: "X"))
      File.write(file, { kind: "groups", entries: [ { name: "Foo bar", action: "parent", target: "A" },
                                                    { name: "Gone", action: "merge_into", target: "A" } ] }.to_json)
      expect { task.invoke(file) }.to output("groups.json: missing 2\n  missing: Foo bar\n  missing: Gone\n").to_stdout
      task.reenable
      File.write(file, { kind: "threads", entries: [ { topic_id: topic.id, before: "Y", node: "A", rationale: "r" } ] }.to_json)
      expect { task.invoke(file) }.to output("groups.json: stale 1\n  stale: topic #{topic.id}\n").to_stdout
    end
  end

  it "applies every file of the data dir in name order" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "2-groups.json"), { kind: "groups", entries: [ { name: "g", action: "parent", target: "A" } ] }.to_json)
      File.write(File.join(dir, "1-areas.json"), { kind: "areas", entries: [ { name: "A", summary: "s", category: "C" } ] }.to_json)
      create(:feature_group, name: "g", source: "llm")
      allow(Dir).to receive(:[]).and_call_original
      allow(Dir).to receive(:[]).with(Rails.root.join("db/data/feature_groups/*.json")).and_return(Dir[File.join(dir, "*.json")].reverse)
      expect { task.invoke }.to output("1-areas.json: created 1\n2-groups.json: applied 1\n").to_stdout
    end
  end
end
