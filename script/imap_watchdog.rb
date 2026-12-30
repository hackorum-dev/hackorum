# The worker may be stuck in native code. EOF means it already exited.
parent = Integer(ARGV.fetch(0))
timeout = nil
loop do
  unless IO.select([ STDIN ], nil, nil, timeout)
    Process.kill("KILL", parent) if Process.ppid == parent && parent > 0
    break
  end
  command = STDIN.read(1) or break
  timeout = command == "+" ? Float(ARGV.fetch(1, 300)) : nil
end
