require "digest"
require "fileutils"
require "json"

module Triage
  class BundleWriter
    PROMPT_PATH = Rails.root.join("config/triage/prompt.md")
    SCHEMA_PATH = Rails.root.join("config/triage/result.schema.json")
    MESSAGE_CHAR_CAP = 60_000
    ATTACHMENT_BYTE_CAP = 1_000_000
    NAME_MAX = 200
    TEST_FILES = %w[test.json test.patch debug.patch].freeze
    PLACEHOLDER_RE = /\{\{(\w+)\}\}/

    def self.prompt_version
      Digest::SHA256.hexdigest(File.read(PROMPT_PATH) + File.read(SCHEMA_PATH))[0, 12]
    end

    def self.safe_name(name)
      safe = name.to_s.gsub(/[^A-Za-z0-9._-]/, "_").sub(/\A\.+/, "").last(NAME_MAX)
      safe.empty? ? "attachment" : safe
    end

    def initialize(topic:, previous: nil)
      @topic = topic
      @previous = previous
    end

    def write(dir)
      @dir = dir
      FileUtils.mkdir_p(dir)
      @messages = @topic.messages.includes(:sender, sender_person: :default_alias).order(:created_at, :id).to_a
      Person.preload_public_visibility(@messages.filter_map(&:sender_person))
      write_readme
      FileUtils.cp(SCHEMA_PATH, path("result.schema.json"))
      write_messages
      skipped = write_attachments
      write_topic(skipped)
      write_links
      candidates = Candidates.new(@topic).call
      write_candidates(candidates)
      write_previous if @previous
      index = { "message_count" => @messages.size, "through_message_id" => @messages.last&.id,
                "candidate_topic_ids" => candidates.map { |c| c.topic.id } }
      write_json("index.json", index)
      index
    end

    private

    def path(*parts) = File.join(@dir, *parts)

    def write_json(name, data, base: @dir)
      File.write(File.join(base, name), JSON.pretty_generate(data))
    end

    def iso(time) = time&.utc&.iso8601

    def ordinal(n) = format("%03d", n)

    def write_readme
      values = { "topic_id" => @topic.id.to_s, "title" => @topic.title.to_s }
      File.write(path("README.md"), File.read(PROMPT_PATH).gsub(PLACEHOLDER_RE) { values.fetch(Regexp.last_match(1), Regexp.last_match(0)) })
    end

    def write_messages
      FileUtils.mkdir_p(path("messages"))
      committers = ContributorMembership.where(contributor_type: "committer", person_id: @messages.map(&:sender_person_id).uniq)
                                        .pluck(:person_id).to_set
      @messages.each_with_index do |m, i|
        flags = [ ("committer" if committers.include?(m.sender_person_id)), ("patch" if m.is_patch_submission) ].compact
        header = [ "From: #{m.sender_display_name}", "Date: #{iso(m.created_at)}",
                   "Message-ID: #{m.message_id}", "Flags: #{flags.join(' ')}" ]
        File.write(path("messages", "#{ordinal(i + 1)}-#{m.id}.md"), "#{header.join("\n")}\n\n#{capped_body(m)}\n")
      end
    end

    def capped_body(message)
      body = MessageBodyText.strip_quotes(message.body).strip
      return body if body.size <= MESSAGE_CHAR_CAP

      "#{body[0, MESSAGE_CHAR_CAP]}\n[... cut #{body.size - MESSAGE_CHAR_CAP} chars]"
    end

    def write_attachments
      FileUtils.mkdir_p(path("attachments"))
      ordinals = @messages.each_with_index.to_h { |m, i| [ m.id, ordinal(i + 1) ] }
      ids = ordinals.keys
      skipped = Attachment.metadata.where(message_id: ids, byte_size: (ATTACHMENT_BYTE_CAP + 1)..).order(:id).pluck(:file_name)
      used = Set.new
      Attachment.where(message_id: ids, byte_size: ..ATTACHMENT_BYTE_CAP).order(:message_id, :id).each do |a|
        File.binwrite(path("attachments", unique_name("#{ordinals[a.message_id]}-#{self.class.safe_name(a.file_name)}", used)),
                      a.decoded_body.to_s)
      end
      skipped
    end

    def unique_name(name, used)
      candidate = name
      extension = File.extname(name)
      stem = name.delete_suffix(extension)
      n = 1
      candidate = "#{stem}-#{n += 1}#{extension}" while used.include?(candidate)
      used << candidate
      candidate
    end

    def write_topic(skipped)
      write_json("topic.json", {
        "id" => @topic.id, "title" => @topic.title, "first_at" => iso(@messages.first&.created_at),
        "last_at" => iso(@messages.last&.created_at), "message_count" => @messages.size,
        "lists" => @topic.mailing_lists.pluck(:identifier).sort,
        "classification" => ClassificationState.find_by(topic_id: @topic.id)&.tags || [],
        "patch_submissions" => @messages.count(&:is_patch_submission), "skipped_attachments" => skipped
      })
    end

    def write_links
      links = TopicLink.where(topic_id: @topic.id).includes(:other_topic).order(:id).map do |l|
        { "topic_id" => l.other_topic_id, "title" => l.other_topic.title, "kind" => l.kind, "direction" => l.direction }
      end
      commitfest = CommitfestPatchCommitfest.joins(:commitfest, commitfest_patch: :commitfest_patch_topics)
                                            .where(commitfest_patch_topics: { topic_id: @topic.id })
                                            .order("commitfests.start_date", "commitfest_patch_commitfests.id")
                                            .pluck("commitfests.name", "commitfest_patch_commitfests.status")
                                            .map { |name, status| { "name" => name, "status" => status } }
      write_json("links.json", { "linked" => links,
                                 "patch_branches" => PatchBranch.where(topic_id: @topic.id).order(:id).pluck(:branch_name),
                                 "commitfest" => commitfest })
    end

    def write_candidates(candidates)
      entries = candidates.map do |c|
        candidate_entry(c, write_test_files(c.topic.id, test_owner(c)))
      end
      write_json("candidates.json", entries)
    end

    def test_owner(candidate)
      run = candidate.run
      return nil unless run&.has_test

      owner = run.test_topic_id ? TriageRun.current(run.test_topic_id) : run
      return nil if owner.nil? || TriageHold.active.where(topic_id: owner.topic_id).exists?

      owner
    end

    def candidate_entry(candidate, has_test)
      run = candidate.run
      result = run.result || {}
      fix = run.commits.select { |c| c.role == "fix" }
      introduced = run.commits.find { |c| c.role == "introduced" }
      { "topic_id" => candidate.topic.id, "title" => candidate.topic.title, "score" => candidate.score, "why" => candidate.why,
        "verdict" => run.verdict, "repro_status" => run.repro_status, "impact" => run.impact, "hardening" => run.hardening,
        "regression" => run.regression, "summary" => result["summary"], "affected_versions" => result["affected_versions"] || [],
        "has_test" => has_test, "test_topic_id" => run.test_topic_id,
        "signatures" => run.checks.select { |c| c.outcome == "fail" }.filter_map(&:signature).uniq,
        "fix_commits" => fix.map { |c| commit_entry(c) },
        "introduced" => (commit_entry(introduced) if introduced) }
    end

    def commit_entry(commit) = { "sha" => commit.sha, "version" => commit.version, "found_by" => commit.found_by }

    def write_test_files(topic_id, owner)
      return false unless owner

      files = owner.files.where(name: TEST_FILES).to_a
      return false unless files.any? { |f| f.name == "test.patch" }

      dir = path("candidates", topic_id.to_s)
      FileUtils.mkdir_p(dir)
      files.each { |f| File.binwrite(File.join(dir, f.name), f.body) }
      true
    end

    def write_previous
      base = path("previous")
      FileUtils.mkdir_p(base)
      @previous.files.each { |f| write_previous_file(base, f) }
      write_json("result.json", @previous.result, base:)
      checks = @previous.checks.order(:id).map do |c|
        { "version" => c.version, "flavor" => c.flavor, "sha" => c.sha, "outcome" => c.outcome,
          "signature" => c.signature, "at_commit" => c.at_commit }
      end
      write_json("checks.json", checks, base:)
    end

    def write_previous_file(base, file)
      target = File.expand_path(File.join(base, file.name))
      return unless Ingestor.upload_name?(file.name) && target.start_with?("#{File.expand_path(base)}/")

      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, file.body)
    end
  end
end
