module BugStateHelpers
  def seeded(**attrs)
    run = create(:triage_run, status: "done", held: nil)
    create(:bug_state, topic: run.topic, triage_run: run, **attrs)
  end

  def frame_get(path, params: nil)
    get path, params:, headers: { "Turbo-Frame" => "topic-triage-modal" }
  end
end

RSpec.configure { |config| config.include BugStateHelpers }
