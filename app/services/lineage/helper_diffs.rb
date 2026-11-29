require "fileutils"
require "open3"
require "tmpdir"

module Lineage
  # Changed-line comparisons the model would otherwise build itself: a
  # patchset against the one before it and its closest earlier one, a commit
  # against its closest patchsets. Files go to diffs/, a summary of each comes
  # back, so the model can pick which to read.
  class HelperDiffs
    DIR = "diffs"
    MAX_LINES = 400
    COMMIT_MATCHES = 2

    # patchsets: index.json entries; parsed: message_id => DiffParser::Result or nil
    def initialize(dir:, patchsets:, parsed:)
      @dir = dir
      @ordinals = patchsets.to_h { |p| [ p["message_id"], p["ordinal"] ] }
      @parsed = parsed
    end

    # pairs: pairs.json entries -> { later message_id => [summaries] }
    def patchsets(pairs)
      usable = pairs.select { |p| related?(p["metrics"]) && @parsed[p["later_message_id"]] && @parsed[p["earlier_message_id"]] }
      usable.group_by { |p| p["later_message_id"] }.to_h do |later, list|
        previous = list.max_by { |p| p["earlier_ordinal"] }
        closest = list.max_by { |p| [ p["metrics"]["changed_jaccard"].to_f, p["earlier_ordinal"] ] }
        paths = [ previous, closest ].uniq.map do |p|
          earlier = p["earlier_message_id"]
          write("#{label(later)}-vs-#{label(earlier)}", patchset_name(earlier), patchset_name(later),
                @parsed[earlier], @parsed[later])
        end
        [ later, paths ]
      end
    end

    # scores: commit_scores entries of this commit -> [summaries]
    def commit(sha, parsed_commit, scores)
      return [] unless parsed_commit

      scores.select { |s| related?(s["metrics"]) && @parsed[s["message_id"]] }
            .max_by(COMMIT_MATCHES) { |s| s["metrics"]["changed_jaccard"].to_f }
            .map do |s|
              id = s["message_id"]
              write("#{sha}-vs-#{label(id)}", patchset_name(id), "commit #{sha}", @parsed[id], parsed_commit)
            end
    end

    private

    def related?(metrics) = metrics.is_a?(Hash) && !metrics["unparsed"] && metrics["file_jaccard"].to_f.positive?

    def label(message_id) = format("%03d", @ordinals.fetch(message_id))

    def patchset_name(message_id) = "patchset #{label(message_id)} [msg:#{message_id}]"

    def write(name, old_name, new_name, old, new)
      path = File.join(DIR, "#{name}.diff")
      FileUtils.mkdir_p(File.join(@dir, DIR))
      text, summary = render(old_name, new_name, old, new)
      File.write(File.join(@dir, path), text)
      { "file" => path, **summary, "lines" => text.lines.size }
    end

    # -> [text, summary]
    def render(old_name, new_name, old, new)
      head = [ "# #{new_name} against #{old_name}: changed lines only.",
               "# Each line is a +/- line of a patch. First column: \"-\" only in #{old_name.split(' [').first},",
               "# \"+\" only in #{new_name.split(' [').first}, \" \" in both. \"@@\" lines are hunk headings, \"...\" skips.",
               "# Whitespace-only differences and blank lines are not shown.", "" ]
      a = by_path(old)
      b = by_path(new)
      common = (a.keys & b.keys).sort
      diffs = interdiff(common.map { |p| [ a[p], b[p] ] })
      lines = common.each_with_index.flat_map { |p, i| diffs[i] ? [ "=== #{p}", *diffs[i], "" ] : [] }
      lines += (b.keys - a.keys).sort.map { |p| "=== only in #{new_name.split(' [').first}: #{p} (#{count(b[p])})" }
      lines += (a.keys - b.keys).sort.map { |p| "=== only in #{old_name.split(' [').first}: #{p} (#{count(a[p])})" }
      same = common.reject.with_index { |_, i| diffs[i] }
      lines << "=== same in both: #{same.join(', ')}" if same.any?
      summary = { "changed_lines" => diffs.compact.sum { |d| d.count { |l| l.start_with?("+", "-") } },
                  "files_changed" => diffs.compact.size, "files_same" => same.size,
                  "files_added" => (b.keys - a.keys).size, "files_dropped" => (a.keys - b.keys).size }
      if lines.size > MAX_LINES
        cut = lines.size - MAX_LINES
        lines = lines.first(MAX_LINES) + [ "# ... #{cut} more lines cut, compare the patch files for the rest" ]
        summary["cut"] = true
      end
      [ (head + lines).join("\n") + "\n", summary ]
    end

    def by_path(result)
      result.files.group_by(&:path).transform_values { |fs| fs.flat_map { |f| Array(f.changes) } }
                  .reject { |_, changes| changes.none? { |c| c.start_with?("+", "-") } }
    end

    def count(changes)
      n = changes.count { |c| c.start_with?("+", "-") }
      "#{n} #{n == 1 ? 'line' : 'lines'}"
    end

    # [[old changes, new changes]] -> per pair the diff lines, nil when equal
    def interdiff(pairs)
      return [] if pairs.empty?

      Dir.mktmpdir do |tmp|
        %w[a b].each { |side| FileUtils.mkdir_p(File.join(tmp, side)) }
        pairs.each_with_index do |(old, new), i|
          File.write(File.join(tmp, "a", i.to_s), old.join("\n") + "\n")
          File.write(File.join(tmp, "b", i.to_s), new.join("\n") + "\n")
        end
        out, err, status = Open3.capture3("git", "diff", "--no-index", "--no-color", "-b", "-U1", "a", "b", chdir: tmp)
        raise "git diff --no-index failed: #{err}" if status.exitstatus.nil? || status.exitstatus > 1

        sections(out, pairs.size)
      end
    end

    def sections(out, size)
      result = Array.new(size)
      current = nil
      out.each_line(chomp: true) do |line|
        if (m = line.match(%r{\Adiff --git a/a/(\d+) b/b/\d+}))
          current = result[m[1].to_i] = []
        elsif current.nil? || (current.empty? && !line.start_with?("@@ -"))
          next
        elsif line.start_with?("@@ -")
          current << "..."
        elsif !line.start_with?("\\")
          current << line
        end
      end
      result.map { |lines| lines&.drop_while { |l| l == "..." }.presence }
    end
  end
end
