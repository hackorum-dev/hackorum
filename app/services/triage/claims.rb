require "fileutils"

module Triage
  class Claims
    Error = Class.new(StandardError)
    Conflict = Class.new(Error)
    NotReady = Class.new(Error)

    LOCK_KEY = "triage_claim"
    RESULT_FIELDS = %i[exit_code failure_kind model effort job_dir input_tokens cached_input_tokens output_tokens].freeze
    STORED_FIELDS = %i[failure_kind model effort input_tokens cached_input_tokens output_tokens].freeze

    def self.bundles_root = Pathname.new(ENV["TRIAGE_BUNDLES_ROOT"].presence || Rails.root.join("tmp/triage_bundles"))
    def self.bundle_dir(id) = bundles_root.join(id.to_s)
    def self.tar_path(id) = bundles_root.join("#{id}.tar.gz")

    def self.claim(worker:, phases: Queue::PHASES)
      ready!
      AdvisoryLock.with_lock(LOCK_KEY, wait: true) do
        Queue.sweep!
        prune!
        topic, phase = Queue.next(phases: phases)
        next unless topic

        TriageRun.transaction do
          run = TriageRun.create!(
            topic: topic, status: "claimed", phase: phase, worker: worker,
            claimed_at: Time.current, started_at: Time.current,
            prompt_version: BundleWriter.prompt_version,
            message_count: topic.message_count, through_message_id: topic.last_message_id
          )
          TriageRequest.open.where(topic_id: topic.id).update_all(triage_run_id: run.id) if phase == "requeue"
          run
        end
      end
    end

    def self.bundle_tar(run)
      TriageRun.transaction do
        run.lock!
        claimed!(run)
        previous = TriageRun.current(run.topic_id) if run.phase == "requeue"
        dir = bundle_dir(run.id)
        FileUtils.rm_rf(dir)
        index = BundleWriter.new(topic: run.topic, previous: previous).write(dir.to_s)
        system("tar", "-czf", tar_path(run.id).to_s, "-C", dir.to_s, ".", exception: true)
        FileUtils.rm_rf(dir)
        run.update!(message_count: index["message_count"], through_message_id: index["through_message_id"],
                    claimed_at: Time.current)
        tar_path(run.id)
      end
    rescue Conflict, ActiveRecord::RecordNotFound
      raise
    rescue => e
      cleanup(run.id)
      error = "#{e.class}: #{e.message}"
      TriageRun.transaction do
        run.lock!
        run.finish!(status: "failed", failure_kind: "bundle", error: error) if run.status == "claimed"
      end
      raise Conflict, "run #{run.id} bundle failed: #{error}"
    end

    def self.preview_tar(topic)
      FileUtils.mkdir_p(bundles_root)
      token = SecureRandom.hex(8)
      dir = bundles_root.join("preview-#{topic.id}-#{token}")
      tmp = bundles_root.join("preview-#{topic.id}-#{token}.tar.gz.tmp")
      final = bundles_root.join("preview-#{topic.id}.tar.gz")
      BundleWriter.new(topic: topic, previous: nil).write(dir.to_s)
      system("tar", "-czf", tmp.to_s, "-C", dir.to_s, ".", exception: true)
      File.rename(tmp, final)
      final
    ensure
      FileUtils.rm_rf(dir) if dir
      FileUtils.rm_f(tmp) if tmp
    end

    def self.heartbeat!(run)
      TriageRun.transaction do
        run.lock!
        claimed!(run)
        run.update!(claimed_at: Time.current)
      end
    end

    def self.result!(run, fields, result_path: nil, files: {})
      merged = false
      TriageRun.transaction do
        Topic.hold_off_merge!(run.topic_id)
        run.lock!
        claimed!(run)
        if run.topic.merged_into_topic_id
          run.destroy!
          merged = true
          next
        end
        fields = fields.to_h.symbolize_keys
        stored = fields.slice(*STORED_FIELDS)
        duration = fields[:duration_s]&.to_f
        if fields[:timed_out]
          run.assign_attributes(stored)
          run.finish!(status: "timeout", error: "killed after timeout", duration_s: duration)
        elsif fields[:exit_code].to_i != 0
          head = [ "agent exit #{fields[:exit_code]}", fields[:error_message].presence ].compact.join(": ")
          run.assign_attributes(stored)
          run.finish!(status: "failed", failure_kind: stored[:failure_kind].presence || "agent",
                      error: [ head, fields[:stderr_tail].presence ].compact.join("\n"), duration_s: duration)
        elsif result_path.nil? || !File.exist?(result_path)
          run.assign_attributes(stored.except(:failure_kind))
          run.finish!(status: "failed", failure_kind: "upload", error: "result file missing", duration_s: duration)
        else
          run.assign_attributes(stored.except(:failure_kind))
          ingest!(run, result_path, files, stored.except(:failure_kind))
          run.update!(duration_s: duration) if duration
        end
      end
      cleanup(run.id)
      raise Conflict, "run #{run.id}: topic was merged away" if merged
      run
    end

    def self.release!(run)
      TriageRun.transaction do
        run.lock!
        claimed!(run)
        run.destroy!
      end
      cleanup(run.id)
    end

    def self.ingest!(run, result_path, files, stored)
      TriageRun.transaction(requires_new: true) do
        Ingestor.new(run).call(result_path.to_s, files: files)
      end
    rescue Ingestor::StorageError => e
      fail_run!(run, stored, "ingest", e.message)
    rescue Ingestor::Error => e
      fail_run!(run, stored, "schema", e.message)
    rescue => e
      fail_run!(run, stored, "ingest", "#{e.class}: #{e.message}")
    end

    def self.fail_run!(run, stored, kind, error)
      run.reload.assign_attributes(stored)
      run.finish!(status: "failed", failure_kind: kind, error: error)
    end

    def self.ready!
      return if Triage.ready?

      raise NotReady, "triage setup has not run (bot user or tags missing): run Triage::Setup.call!"
    end

    def self.prune!
      return unless bundles_root.directory?
      live = TriageRun.claimed.pluck(:id).to_set
      bundles_root.each_child do |path|
        id = path.basename.to_s[/\A(\d+)(\.tar\.gz)?\z/, 1]
        if id
          FileUtils.rm_rf(path) unless live.include?(id.to_i)
        elsif path.basename.to_s.start_with?("preview-") && path.mtime < 1.hour.ago
          FileUtils.rm_rf(path)
        end
      rescue Errno::ENOENT
        next
      end
    end

    def self.cleanup(id)
      FileUtils.rm_rf(bundle_dir(id))
      FileUtils.rm_f(tar_path(id))
    end

    def self.claimed!(run)
      raise Conflict, "run #{run.id} is #{run.status}" unless run.status == "claimed"
    end
    private_class_method :ingest!, :fail_run!, :ready!, :prune!, :cleanup, :claimed!
  end
end
