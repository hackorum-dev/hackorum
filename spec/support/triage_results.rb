module TriageResults
  def triage_result(overrides = {})
    {
      "verdict" => "confirmed_bug",
      "repro" => { "status" => "reproduced", "how" => "ran the test", "reason" => "crashes", "reporter_versions" => [ "17.2" ] },
      "test" => { "reused_from" => nil },
      "fix" => { "status" => "none_found", "commits" => [], "evidence" => "" },
      "introduced_by" => nil,
      "affected_versions" => [ "17" ],
      "impact" => { "effect" => "crash", "reach" => "ordinary", "level" => "high", "production_effect" => "server restarts", "rationale" => "easy to hit" },
      "hardening" => { "is" => false, "reason" => "" },
      "regression" => false,
      "security" => { "is_security" => false, "attacker" => "", "lacks" => "", "gains" => "", "reason" => "" },
      "related" => [],
      "same_as" => [],
      "findings" => [],
      "summary" => "The server crashes."
    }.merge(overrides)
  end

  def triage_matrix(outcomes = { "15/debug" => "pass", "17/debug" => "fail" })
    cells = outcomes.to_h do |key, outcome|
      signature = outcome == "fail" ? { "checks" => [ "x" ], "crash" => nil, "diff_sha" => nil, "excerpt" => "boom" } : nil
      [ key, { "outcome" => outcome, "signature" => signature, "sha" => "a" * 40, "duration_s" => 1.5,
               "custom" => false, "log" => nil, "reason" => nil } ]
    end
    { "module" => "t", "cells" => cells, "mismatches" => [] }
  end

  def triage_files(dir, matrix: triage_matrix("15/debug" => "pass", "17/debug" => "fail"), extra: {})
    contents = { "test.json" => JSON.dump("kind" => "regress", "module" => "t", "tests" => [ "t" ]), "test.patch" => "diff --git a/x b/x\n",
                 "matrix.json" => JSON.dump(matrix) }.merge(extra)
    contents.each_with_index.to_h do |(name, body), i|
      path = File.join(dir, "#{i}.bin")
      File.binwrite(path, body)
      [ name, path ]
    end
  end
end

RSpec.configure do |config|
  config.include TriageResults
end
