require "digest"
require "fileutils"
require "json"

module Lineage
  class JobBundle
    PROMPT_PATH = Rails.root.join("config/lineage/prompt.md")
    SCHEMA_PATH = Rails.root.join("config/lineage/result.schema.json")
    SCHEMA_FILE = "result.schema.json"
    MODE_SECTION_RE = %r{^<!-- ([a-z ]+) -->\n(.*?)^<!-- /\1 -->\n}m
    REPLY_PREFIX_RE = /\A(?:\s*(?:re|fwd?|aw|sv)(?:\[\d+\])?:\s*)+/i
    # "-- " line to the end
    SIGNATURE_RE = /\n-- \n.*\z/m

    def self.prompt_version = Digest::SHA256.hexdigest(File.read(PROMPT_PATH) + File.read(SCHEMA_PATH))[0, 12]

    def initialize(run:, topic:, patchsets:, candidates:, pairs:, branches:, previous:, mode:,
                   base_run: nil, new_patchset_ids: nil)
      @run = run
      @topic = topic
      @patchsets = patchsets
      @candidates = candidates
      @pairs = pairs
      @branches = branches
      @previous = previous
      @mode = mode
      @base_run = base_run
      @new_patchset_ids = new_patchset_ids
    end

    def write(dir)
      messages = @topic.messages.includes(:sender, :attachments, sender_person: :default_alias).order(:created_at, :id).to_a
      Person.preload_public_visibility(messages.filter_map(&:sender_person))
      write_messages(dir, messages)
      File.write(File.join(dir, "index.json"), JSON.pretty_generate(index(messages)))
      File.write(File.join(dir, "pairs.json"), JSON.generate(@pairs.map { |p| p.transform_keys(&:to_s) }))
      File.write(File.join(dir, "README.md"), readme(messages))
      # codex gets this copy, so prompt and schema come from the same checkout
      File.write(File.join(dir, SCHEMA_FILE), JSON.pretty_generate(schema))
      messages.last&.id
    end

    private

    # suggested reviewers (Task 3b) only in full runs
    def schema
      schema = JSON.parse(File.read(SCHEMA_PATH))
      return schema if @mode == "full"

      %w[verdicts extra_commits].each do |key|
        item = schema.dig("properties", key, "items")
        item["properties"].delete("suggested_reviews")
        item["required"].delete("suggested_reviews")
      end
      schema
    end

    def index(messages)
      by_id = messages.index_by(&:id)
      {
        "topic" => { "id" => @topic.id, "title" => @topic.title,
                     "lists" => @topic.mailing_lists.map(&:identifier),
                     "message_count" => messages.size },
        "mode" => @mode,
        "through_message_id" => messages.last&.id,
        "patchsets" => @patchsets.map { |p| patchset_entry(p, by_id) },
        "candidates" => @candidates.map { |c| candidate_entry(c) },
        "previous" => @previous
      }.merge(update_keys(messages))
    end

    # update runs: what is new since the base run
    def update_keys(messages)
      return {} unless @base_run

      { "since_message_id" => @base_run.through_message_id,
        "new_message_ordinals" => messages.each_with_index.filter_map { |m, i| i + 1 if Updates.new_message?(@base_run, m) } }
    end

    def patchset_entry(p, by_id)
      entry = {
        "ordinal" => p.ordinal, "message_id" => p.message.id,
        "date" => p.message.created_at.iso8601, "sender" => (by_id[p.message.id] || p.message).sender_display_name,
        "dir" => "patchsets/#{format('%03d', p.ordinal)}",
        "files" => p.files.map { |f| File.basename(f) },
        "subjects" => p.parsed&.subjects || [],
        "changed_files" => p.parsed&.files&.map(&:path)&.uniq&.size || 0,
        "parse_error" => p.parse_error,
        "nocfbot" => p.nocfbot,
        "nocfbot_files" => p.message.attachments.select(&:nocfbot?).map { |a|
          File.basename(a.file_name).sub(PatchBranches::PatchsetExtractor::WRAPPER_SUFFIX, "")
        }
      }
      entry["new"] = @new_patchset_ids.include?(p.message.id) if @base_run
      branch = @branches[p.message.id]
      entry["branch"] = branch.transform_keys(&:to_s) if branch
      entry
    end

    def candidate_entry(c)
      commit = c[:commit]
      { "sha" => commit.sha, "subject" => commit.subject, "committed_at" => commit.committed_at.iso8601,
        "committer" => commit.committer_name, "origin" => c[:origin],
        "backports" => Array(c[:backports]).map(&:sha), "reviewers" => c[:reviewers] || [],
        "overlap" => c[:overlap]&.transform_keys(&:to_s) }
        .merge(c.key?(:other_threads) ? { "other_threads" => c[:other_threads] } : {})
        .merge(c[:recheck] ? { "recheck" => true } : {})
    end

    def write_messages(dir, messages)
      mdir = File.join(dir, "messages")
      FileUtils.mkdir_p(mdir)
      set_by_id = @patchsets.index_by { |p| p.message.id }
      messages.each_with_index do |m, i|
        ordinal = i + 1
        header = [
          "Message: ##{ordinal} (id #{m.id})",
          "From: #{m.sender_display_name} <#{m.sender&.email}>",
          "Date: #{m.created_at.iso8601}"
        ]
        header << "Subject: #{m.subject}" unless same_subject?(m.subject)
        header << "Patchset: patchsets/#{format('%03d', ordinal)}" if set_by_id[m.id]
        header << "Attachments: #{m.attachments.map(&:file_name).join(', ')}" if m.attachments.any?
        body = MessageBodyText.strip_quotes(m.body).sub(SIGNATURE_RE, "\n")
        File.write(File.join(mdir, format("%03d.txt", ordinal)), header.join("\n") + "\n\n" + body)
      end
    end

    # the README has the thread title, a reply's "Re: <title>" adds nothing
    def same_subject?(subject) = subject.to_s.sub(REPLY_PREFIX_RE, "").strip.casecmp?(@topic.title.to_s.strip)

    def readme(messages)
      resolve_modes(File.read(PROMPT_PATH))
          .gsub("{{mode}}") { @mode }
          .gsub("{{run_id}}") { @run.id.to_s }
          .gsub("{{topic_id}}") { @topic.id.to_s }
          .gsub("{{title}}") { @topic.title.to_s }
          .gsub("{{message_count}}") { messages.size.to_s }
          .gsub("{{patchset_count}}") { @patchsets.size.to_s }
          .gsub("{{candidate_count}}") { @candidates.size.to_s }
    end

    def modes = [ @mode, @patchsets.any? ? "patches" : "nopatch" ]

    # outer sections first, then the ones they contained
    def resolve_modes(text)
      loop do
        out = text.gsub(MODE_SECTION_RE) { Regexp.last_match(1).split.intersect?(modes) ? Regexp.last_match(2) : "" }
        return out if out == text
        text = out
      end
    end
  end
end
