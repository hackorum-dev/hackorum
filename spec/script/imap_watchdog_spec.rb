require "rails_helper"

RSpec.describe "IMAP watchdog" do
  it "ends a stalled worker even after an earlier deadline was cancelled" do
    program = <<~'WORKER'
      require "rbconfig"
      pipe = IO.popen([ RbConfig.ruby, "--disable-gems", "script/imap_watchdog.rb", Process.pid.to_s, "0.2" ], "w")
      pipe.sync = true
      pipe.write("+-")
      sleep 0.5
      puts "finished"
      STDOUT.flush
      pipe.write("+")
      sleep 5
    WORKER
    output = IO.popen([ { "RUBYOPT" => nil }, RbConfig.ruby, "--disable-gems", "-e", program ], &:read)
    expect(output).to eq("finished\n")
    expect($?.termsig).to eq(Signal.list["KILL"])
  end
end
