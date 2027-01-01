# fakes of the triage processor's members for the runner, sandbox check and job specs
module TriageFakes
  # the container box: records each run (its arguments, the job dir's entries, the schema file it found) and answers
  # with the next step. A step is the text written to out, a Hash with out:, err: and fields of the container's
  # result, or a Proc that takes the run's arguments and returns either.
  class Box
    attr_reader :calls, :entries, :schemas, :aborted

    def initialize(*steps)
      @steps = steps
      @calls = []
      @entries = []
      @schemas = []
    end

    def push(*steps)
      @steps.push(*steps)
      self
    end

    def run(**kw)
      @calls << kw
      @entries << Dir.children(kw[:job_dir]).sort
      @schemas << schema(kw[:job_dir])
      step = @steps.shift or raise "unexpected box run"
      step = step.call(kw) if step.respond_to?(:call)
      step = { out: step } unless step.is_a?(Hash)
      File.binwrite(kw[:out], step.fetch(:out, "").to_s)
      File.binwrite(kw[:err], step.fetch(:err, "").to_s)
      Triage::Processor::ContainerRun::Result.new(
        exit_code: 0, timed_out: false, aborted: false, duration_s: 2.5,
        **step.slice(:exit_code, :timed_out, :aborted, :duration_s)
      )
    end

    def analyse(**) = run(**)

    def abort!
      @aborted = true
    end

    private

    def schema(dir)
      path = File.join(dir, "result.schema.json")
      File.lstat(path).file? ? File.read(path) : File.lstat(path).ftype
    rescue Errno::ENOENT
      nil
    end
  end

  # the login home a job checks and scrubs with
  class Home
    attr_reader :forgotten, :logins
    attr_accessor :secrets, :no_login, :forget_error

    def initialize(secrets)
      @secrets = secrets
      @forgotten = []
      @logins = 0
    end

    def ensure_login!
      @logins += 1
      raise Triage::Processor::CodexHome::NoLogin, "codex login auth.json is missing, run: task triage-login" if @no_login

      true
    end

    def forget_conversation(id)
      raise @forget_error if @forget_error

      @forgotten << id
      []
    end
  end

  class Completer
    attr_reader :calls
    attr_accessor :error

    def initialize = @calls = 0

    def call(paths)
      @calls += 1
      raise @error if @error

      FileUtils.mkdir_p(File.join(paths.job_dir, "branches.git", "objects"))
      nil
    end
  end

  # answers with the queued outcomes; the test counts as unchanged when test/ is as the last verification saw it
  class Verifier
    attr_reader :calls, :outcomes
    attr_accessor :unchanged, :unchanged_calls, :verified_patch

    def initialize(*outcomes)
      @calls = []
      @outcomes = outcomes
      @unchanged_calls = 0
      @verified_patch = "abc"
    end

    def call(paths, result)
      @calls << result
      @seen = manifest(paths)
      @seen_tree = tree(paths)
      outcome = @outcomes.shift or raise "unexpected verification"
      outcome.respond_to?(:call) ? outcome.call(paths, result) : outcome
    end

    def unchanged?(paths)
      @unchanged_calls += 1
      @unchanged.nil? ? manifest(paths) == @seen : @unchanged
    end

    def test_unchanged?(paths)
      !@verified_patch.nil? && (@unchanged.nil? ? tree(paths) == @seen_tree : @unchanged)
    end

    private

    def manifest(paths)
      File.read(File.join(paths.job_dir, "test", "test.json"))
    rescue SystemCallError
      nil
    end

    def tree(paths)
      dir = File.join(paths.job_dir, "test")
      Dir.glob("**/*", base: dir).sort.map do |rel|
        path = File.join(dir, rel)
        [ rel, File.file?(path) ? File.read(path) : :dir ]
      end
    end
  end

  class Uploads
    attr_reader :calls
    attr_accessor :extra

    def initialize
      @calls = []
      @extra = {}
    end

    def collect(paths, result, outcome, last_turn:)
      @calls << { result:, outcome:, last_turn: }
      patch = File.join(paths.job_dir, "test.patch")
      File.write(patch, "a test")
      { "test.patch" => patch, "logs/agent-stderr.txt" => paths.stderr(last_turn) }.merge(@extra)
    end
  end

  class Quota
    attr_reader :reads, :nows
    attr_accessor :verdict, :error

    def initialize
      @reads = 0
      @nows = []
      @verdict = [ :go ]
    end

    def read
      @reads += 1
      raise @error if @error

      { "primary" => :bucket }
    end

    def decide(_buckets, now:)
      @nows << now
      @verdict
    end
  end
end
