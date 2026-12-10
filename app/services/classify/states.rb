module Classify
  module States
    FIELDS = ClassificationState::FIELDS

    module_function

    def values_from_run(run)
      sized = SIZED_KINDS.include?(run.kind)
      {
        "kind" => run.kind,
        "size" => sized ? run.size : nil,
        "enhancement" => sized ? run.enhancement == true : nil,
        "not_a_bug" => run.kind == "bug" && run.not_a_bug == true
      }
    end

    def from_run!(run)
      state = ClassificationState.lock.find_by(topic_id: run.topic_id)
      values = values_from_run(run)
      return ClassificationState.create!(topic_id: run.topic_id, classification_run_id: run.id, **values.symbolize_keys) unless state

      if state.human
        old = state.classification_run_id && ClassificationRun.find_by(id: state.classification_run_id)
        diff = changes(old ? values_from_run(old) : state.slice(*FIELDS), values)
        state.update!(classification_run_id: run.id, llm_differs: state.llm_differs || diff.any?)
      else
        diff = changes(state.slice(*FIELDS), values)
        state.update!(classification_run_id: run.id, **values.symbolize_keys)
      end
      log_rerun(state, diff, run)
      state
    end

    def backfill!(skipped: [])
      ids = ClassificationRun.done.where.not(topic_id: ClassificationState.select(:topic_id)).distinct.pluck(:topic_id)
      bot_id = Classify.bot_user_id
      ids.sum do |topic_id|
        run = ClassificationRun.done.where(topic_id: topic_id).order(:created_at, :id).last
        next 0 unless run

        begin
          seed_topic!(run, bot_id)
          1
        rescue ActiveRecord::RecordInvalid => e
          skipped << { topic_id: topic_id, run_id: run.id, error: e.record.errors.full_messages.to_sentence }
          0
        end
      end
    end

    def seed_topic!(run, bot_id)
      note = bot_id && Note.where(topic_id: run.topic_id, global: true, author_id: bot_id).order(:id).last
      values = values_from_run(run)
      human = false
      if note && locked?(note, bot_id)
        human = true
        values = values_from_tags(note.note_tags.order(:id).pluck(:tag), values) unless note.deleted_at
      end
      ClassificationState.create!(topic_id: run.topic_id, classification_run_id: run.id, human: human,
                                  **values.symbolize_keys)
    end

    def locked?(note, bot_id)
      note.deleted_at.present? || (note.last_editor_id.present? && note.last_editor_id != bot_id)
    end

    def values_from_tags(tags, fallback)
      kind = Classify.kind(tags)
      return fallback unless kind

      sized = SIZED_KINDS.include?(kind)
      size = nil
      if sized
        size = Classify.size(tags) || (fallback["kind"] == kind ? fallback["size"] : nil) || "minor"
      end
      {
        "kind" => kind,
        "size" => size,
        "enhancement" => sized ? Classify.enhancement?(tags) : nil,
        "not_a_bug" => kind == "bug" && tags.include?("not-a-bug")
      }
    end

    def changes(old, new)
      FIELDS.each_with_object({}) do |field, diff|
        diff[field] = [ old[field], new[field] ] if old[field] != new[field]
      end
    end

    def log_rerun(state, diff, run)
      return if diff.empty?

      Wiki::Log.record!(domain: "classification", topic_id: state.topic_id, kind: "llm_rerun",
                        diff: diff.merge("classification_run_id" => run.id))
    end
  end
end
