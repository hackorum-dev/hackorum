require "rails_helper"
require "rake"

RSpec.describe "triage:publish" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
  end

  let(:task) { Rake::Task["triage:publish"] }

  before { task.reenable }

  def done_run(**attrs)
    create(:triage_run, verdict: "needs_info", repro_status: "unclear", result: triage_result("verdict" => "needs_info", "impact" => nil, "summary" => "Nothing yet."), **attrs)
  end

  it "writes the bot note of a current published run, and again without changes" do
    Triage::Setup.call!
    run = done_run

    expect { task.invoke }.to output("1\n").to_stdout
    note = Triage::BotNote.new(run.topic).note
    expect(note.body).to end_with("Nothing yet.")

    task.reenable
    expect { task.invoke }.to output("1\n").to_stdout
    expect(Triage::BotNote.new(run.topic).note).to eq(note)
  end

  it "publishes only the newest done run of a topic" do
    Triage::Setup.call!
    old = done_run(created_at: 2.days.ago)
    done_run(topic: old.topic)

    expect { task.invoke }.to output("1\n").to_stdout
  end

  it "keeps the human verdict in the tags of a reviewed bug" do
    Triage::Setup.call!
    run = done_run
    create(:bug_state, topic: run.topic, triage_run: run, verdict: "likely_not_a_bug", impact: nil, effect: nil, human: true)

    expect { task.invoke }.to output("1\n").to_stdout
    tags = Triage::BotNote.new(run.topic).tags
    expect(tags).to include("likely-not-a-bug")
    expect(tags).not_to include("needs-info")
  end

  it "skips a security-held run" do
    Triage::Setup.call!
    run = done_run(held: "security")
    create(:triage_hold, topic: run.topic)

    expect { task.invoke }.to output("0\n").to_stdout
    expect(Triage::BotNote.new(run.topic).note).to be_nil
  end

  it "aborts without the bot user" do
    expect { task.invoke }.to raise_error(SystemExit).and output(/Triage bot user missing/).to_stderr
  end
end
