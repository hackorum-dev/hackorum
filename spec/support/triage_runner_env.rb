# a runner exported in the shell must not pick the runner of the specs; an example may still set one
RSpec.configure do |config|
  config.around do |example|
    saved = ENV.delete("TRIAGE_RUNNER")
    begin
      example.run
    ensure
      saved ? ENV["TRIAGE_RUNNER"] = saved : ENV.delete("TRIAGE_RUNNER")
    end
  end
end
