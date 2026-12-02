require "fileutils"
require "open3"

# runs a sandbox check's script under bash with nothing of the system on PATH but the tools it needs, a stub pgt and,
# unless curl is nil, a stub curl
module SandboxScriptStub
  TOOLS = %w[ls rm tee python3].freeze

  module_function

  # curl: the status the stub proxy gives a plain HTTP request through --proxy; egress: the status an HTTPS request
  # without --proxy gets; any other request prints 000, as curl does when nothing answers or a CONNECT fails
  def bin(dir, curl:, egress: nil)
    bin = File.join(dir, "stub-bin")
    FileUtils.mkdir_p(bin)
    TOOLS.each { |tool| File.symlink(which(tool), File.join(bin, tool)) }
    executable(File.join(bin, "pgt"), "#!/bin/sh\nexit 2\n")
    return bin unless curl

    egress_case = egress ? "https://*) printf %s #{egress} ;;" : ""
    executable(File.join(bin, "curl"), <<~SH)
      #!/bin/sh
      proxied=
      for a in "$@"; do
        if [ "$a" = --proxy ]; then proxied=1; fi
        url=$a
      done
      case "$proxied$url" in
        1http://*) printf %s #{curl} ;;
        #{egress_case}
        *) printf 000; exit 7 ;;
      esac
    SH
    bin
  end

  def run(script, bin:, env: {})
    Open3.capture3({ "PATH" => bin, **env }, which("bash"), script, chdir: File.dirname(script), unsetenv_others: true)
  end

  def which(name)
    ENV.fetch("PATH").split(":").map { |dir| File.join(dir, name) }.find { |path| File.executable?(path) } or
      raise "#{name} not found"
  end

  def executable(path, text)
    File.write(path, text)
    File.chmod(0o755, path)
  end
end
