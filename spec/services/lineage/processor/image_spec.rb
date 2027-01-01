require "rails_helper"

# the real image with a fake model, for both engines: TRIAGE_TEST_IMAGE=hackorum-triage [ENGINE=docker] bundle exec rspec ...
# After a change of the codex version: check the tools it offers, then update config/lineage/codex.tools.json.
RSpec.describe Lineage::Processor::Wiring, "in the triage image", :triage_user,
  skip: ("set TRIAGE_TEST_IMAGE to run the image test" unless ENV["TRIAGE_TEST_IMAGE"]) do
  # not under /tmp, which commands of the agent can write; short, for the proxy socket
  around do |example|
    Dir.mktmpdir("image", "/var/tmp") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  let(:root) { @root }
  let(:secret) { "dummy-secret-of-the-login" }
  let(:jwt) do
    claims = { exp: 9.days.from_now.to_i, "https://api.openai.com/auth" => { chatgpt_plan_type: "pro", chatgpt_account_id: "a", chatgpt_user_id: "u" } }
    [ { alg: "none" }, claims ].map { |part| Base64.urlsafe_encode64(part.to_json, padding: false) }.join(".") + ".#{secret}"
  end

  before do
    FileUtils.mkdir_p(File.join(root, "codex-home"))
    tokens = { id_token: jwt, access_token: jwt, refresh_token: secret, account_id: "a" }
    File.write(File.join(root, "codex-home", "auth.json"),
               { auth_mode: "chatgpt", OPENAI_API_KEY: nil, tokens:, last_refresh: Time.now.utc.iso8601 }.to_json)
    GitFixtureRepo.new(File.join(root, "src")).commit(subject: "Add x", files: { "a" => "1\n" })
    system("git", "clone", "-q", "--mirror", File.join(root, "src"), File.join(root, "repo.git"), exception: true)
  end

  # a runner whose codex talks to the fake model next to it in the container
  def faked(wiring, model, steps)
    wiring.runner(model:, effort: "low", timeout: 60).tap do |runner|
      real = runner.method(:command)
      allow(runner).to receive(:command) do |paths|
        cmd = real.call(paths)
        url = "http://127.0.0.1:18700"
        cmd.insert(2, "-c", %(openai_base_url="#{url}/v1"), "-c", %(chatgpt_base_url="#{url}/backend-api/"))
        [ "sh", "-c", 'python3 -I fake_model.py 18700 requests.jsonl "$0" & sleep 1; exec "$@"', steps.to_json, *cmd ]
      end
    end
  end

  def offered(request)
    named = request.fetch("input").select { |i| i["type"] == "additional_tools" }.flat_map { |i| i["tools"] }
    named = named.flat_map { |ns| ns.fetch("tools").map { |t| [ ns["name"], t ] } } + request.fetch("tools", []).map { |t| [ "functions", t ] }
    nested = named.flat_map { |_, t| t["description"].to_s.scan(/declare const tools: \{ (\w+)\(/).flatten }
    (named.map { |ns, t| ns == "functions" ? t["name"] || t["type"] : "#{ns}.#{t["name"]}" } + nested).sort
  end

  { "lineage" => Lineage::MODEL, "classify" => Classify::MODEL }.each do |kind, model|
    it "passes the check, offers only the listed tools and keeps the login from commands for #{kind}" do
      wiring = described_class.new(kind, root:, image: ENV["TRIAGE_TEST_IMAGE"])
      wiring.ready!

      paths = wiring.paths(7, Process.pid).create!
      File.write(File.join(paths.job_dir, wiring.kind.stdin_file), "the thread")
      FileUtils.cp(Rails.root.join("spec/fixtures/lineage/fake_model.py"), paths.job_dir)
      look = "cat #{root}/codex-home/auth.json /proc/[0-9]*/environ; echo seen; ln -s /etc/passwd result.json"
      result = faked(wiring, model, [ { cmd: look }, { final: '{"story":["x"]}' } ]).call(paths)

      expect(result).to have_attributes(exit_code: 0, failure_kind: nil)
      expect(File.read(paths.result)).to eq('{"story":["x"]}')
      events = File.read(paths.events(1))
      expect(events).to include("seen")
      expect(events).not_to include(secret)
      expect(Dir.exist?(File.join(root, "codex-home", "sessions"))).to be(false)
      request = JSON.parse(File.foreach(File.join(paths.job_dir, "requests.jsonl")).first)
      expect(offered(request)).to eq(Lineage::Processor::StartCheck::TOOLS.fetch(kind).sort)
    end
  end
end
