# settings exported in the shell must not change the specs; an example may still set them
RSpec.configure do |config|
  config.around do |example|
    names = %w[TRIAGE_RUNNER TRIAGE_CODEX_ACCESS_PROGRAM]
    saved = names.to_h { |name| [ name, ENV.delete(name) ] }
    begin
      example.run
    ensure
      saved.each { |name, value| value ? ENV[name] = value : ENV.delete(name) }
    end
  end
end
