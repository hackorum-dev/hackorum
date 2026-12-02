module Triage
  module TopicMerge
    TEST_FILES = %w[test.json test.patch debug.patch].freeze

    def self.bot_note_ids(topic)
      bot_id = Triage.bot_user_id
      return [] unless bot_id

      Note.where(topic_id: topic.id, global: true, author_id: bot_id).pluck(:id)
    end

    def self.call(source:, target:, source_bot_note_ids: [])
      move_dismissals(source, target)
      target_held = TriageHold.active.exists?(topic_id: target.id)
      if TriageRun.done.exists?(topic_id: target.id)
        keep(source, target, source_bot_note_ids)
      else
        Note.where(id: source_bot_note_ids).destroy_all if target_held
        inherit(source, target)
        TriageRun.where(test_topic_id: source.id).update_all(test_topic_id: target.id)
        own_tests!(TriageRun.where(topic_id: target.id, test_topic_id: target.id))
      end
    end

    def self.move_dismissals(source, target)
      TriageDismissal.where(topic_id: source.id).or(TriageDismissal.where(other_topic_id: source.id)).to_a.each do |d|
        if d.commit_id
          d.update!(topic_id: target.id) unless TriageDismissal.commit_dismissed?(target.id, d.commit_id)
        else
          other = d.topic_id == source.id ? d.other_topic_id : d.topic_id
          unless other == target.id || TriageDismissal.link_dismissed?(target.id, other)
            low, high = TriageLink.pair(target.id, other)
            d.update!(topic_id: low, other_topic_id: high)
            next
          end
        end
        d.destroy! if d.persisted? && (d.topic_id == source.id || d.other_topic_id == source.id)
      end
      Triage::Dismissals.apply!(target.id)
    end
    private_class_method :move_dismissals

    def self.keep(source, target, note_ids)
      Note.where(id: note_ids).destroy_all
      adopt_tests!(source, target)
      TriageRequest.where(topic_id: source.id).delete_all
      run_ids = TriageRun.where(topic_id: source.id).pluck(:id)
      TriageLink.where(triage_run_id: run_ids).update_all(triage_run_id: nil)
      TriageHold.where(triage_run_id: run_ids).update_all(triage_run_id: nil)
      TriageRun.where(id: run_ids).delete_all
      TriageLink.for_topic(source.id).delete_all
      TriageHold.where(topic_id: source.id).where.not(decided_at: nil).delete_all
      move_holds(source, target)
    end
    private_class_method :keep

    def self.adopt_tests!(source, target)
      reusers = TriageRun.where(test_topic_id: source.id).where.not(topic_id: source.id)
      owner = TriageRun.current(source.id)
      held = TriageHold.active.exists?(topic_id: source.id) || (owner&.held == "security" && owner.released_at.nil?)
      if held
        reusers.where.not(topic_id: target.id).update_all(has_test: false, test_topic_id: nil)
        reusers = reusers.where(topic_id: target.id)
      end
      files = owner ? owner.files.where(name: TEST_FILES).to_a : []
      unless files.any? { |f| f.name == "test.patch" }
        reusers.update_all(has_test: false, test_topic_id: nil)
        return
      end

      reusers.find_each do |run|
        files.each do |f|
          TriageFile.create!(triage_run_id: run.id, name: f.name, kind: f.kind, body: f.body, byte_size: f.byte_size)
        end
        run.update_columns(test_topic_id: nil)
      end
    end
    private_class_method :adopt_tests!

    def self.own_tests!(runs)
      with_patch = TriageFile.where(name: "test.patch").select(:triage_run_id)
      runs.where.not(id: with_patch).update_all(has_test: false, test_topic_id: nil)
      runs.update_all(test_topic_id: nil)
    end
    private_class_method :own_tests!

    def self.inherit(source, target)
      TriageRun.where(topic_id: source.id).update_all(topic_id: target.id)
      TriageCheck.where(topic_id: source.id).update_all(topic_id: target.id)
      TriageCommit.where(topic_id: source.id).update_all(topic_id: target.id)
      repoint_links(source, target)
      if TriageRequest.open.exists?(topic_id: target.id)
        TriageRequest.open.where(topic_id: source.id).delete_all
      end
      TriageRequest.where(topic_id: source.id).update_all(topic_id: target.id)
      move_holds(source, target)
    end
    private_class_method :inherit

    def self.repoint_links(source, target)
      TriageLink.for_topic(source.id).to_a.each do |link|
        other = link.other(source.id)
        link.delete
        next if other == target.id

        TriageLink.upsert_pair!(target.id, other, evidence: link.evidence, source: link.source,
                                                  run: link.triage_run, details: link.details)
      end
    end
    private_class_method :repoint_links

    def self.move_holds(source, target)
      TriageHold.active.where(topic_id: source.id).delete_all if TriageHold.active.exists?(topic_id: target.id)
      TriageHold.where(topic_id: source.id).update_all(topic_id: target.id)
    end
    private_class_method :move_holds
  end
end
