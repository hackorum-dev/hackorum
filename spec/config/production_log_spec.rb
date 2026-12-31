require "rails_helper"

RSpec.describe "Production log" do
  it "is not lost when the process is killed" do
    env = { "RAILS_ENV" => "production", "SECRET_KEY_BASE" => "dummy", "RAILS_LOG_LEVEL" => "info" }
    program = 'require "./config/environment"; Rails.logger.info("still here"); Process.kill("KILL", Process.pid); sleep'
    output = IO.popen([ env, RbConfig.ruby, "-e", program ], chdir: Rails.root.to_s, err: File::NULL, &:read)
    expect($?.termsig).to eq(Signal.list["KILL"])
    expect(output).to include("still here")
  end
end
