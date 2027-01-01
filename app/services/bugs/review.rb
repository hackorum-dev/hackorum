module Bugs
  class Review
    class Stale < StandardError
      def initialize(msg = "The bug was changed since you loaded it")
        super
      end
    end

    class Invalid < StandardError; end

    FIELDS = Seed::FIELDS

    attr_reader :topic, :user

    def initialize(topic:, user:)
      @topic = topic
      @user = user
    end

    def agree!(lock_version:)
      locked(lock_version, need_state: true) { |state| agree(state) }
    end

    def edit!(lock_version:, attrs:, agree_unchanged: true)
      locked(lock_version, need_state: true) { |state| apply(state, normalize(attrs, known_values(state)), agree_unchanged:) }
    end

    def take_llm!(lock_version:)
      locked(lock_version, need_state: true) do |state|
        raise Invalid, "No LLM run for this thread" unless state.triage_run

        values = Values.from_run(state.triage_run)
        check_versions(values["affected_versions"]) if values["affected_versions"] != state.affected_versions
        edit = apply(state, values)
        state.reload.update!(llm_differs: false)
        edit
      end
    end

    def set_group!(group, lock_version:, endorse: false)
      locked(lock_version) { |state| set_group(state, group, endorse:) }
    end

    def add_link!(other, lock_version:, relation: "same_bug")
      locked(lock_version, other: other.id) { add_link(other, relation:) }
    end

    def set_link_relation!(other, relation, lock_version:)
      locked(lock_version, other: other.id) { set_link_relation(other, relation) }
    end

    def dismiss_suggestion!(other, lock_version:)
      locked(lock_version, other: other.id) { dismiss_suggestion(other) }
    end

    def remove_link!(other, lock_version:)
      locked(lock_version, other: other.id) { remove_link(other) }
    end

    def revert!(edit, lock_version:)
      raise Invalid, "This change can not be reverted" unless edit.revertible? && edit.topic_id == topic.id

      other = Topic.find_by(id: edit.diff["other_topic_id"])&.final_topic
      locked(lock_version, other: other&.id) { |state| revert(state, edit, other) }
    end

    private

    def locked(lock_version, need_state: false, other: nil)
      BugState.transaction do
        ids = [ topic.id, other ].compact.uniq.sort
        raise Stale unless Topic.hold_off_merges!(ids)

        state = BugState.where(topic_id: ids).order(:topic_id).lock.to_a.find { |s| s.topic_id == topic.id }
        raise Invalid, "This thread has no bug triage" if need_state && !state
        raise Stale if state && !lock_version.nil? && lock_version.to_i != state.lock_version

        yield state
      end
    end

    def normalize(attrs, known, current = known)
      Values.normalize(attrs, known, current)
    rescue ArgumentError => e
      raise Invalid, e.message
    end

    def check_versions(versions)
      Values.check_version_limits!(versions)
    rescue ArgumentError => e
      raise Invalid, e.message
    end

    def current_values(state)
      state.slice(*FIELDS).to_h
    end

    def known_values(state)
      state.slice(*FIELDS, *Values::TEXT_FIELDS).to_h
    end

    def agree(state)
      raise Invalid, "You already agree with this version" if already_agrees?(state)

      edit = log("agree", {})
      if edit
        pin!
        agree_classification
      end
      edit
    end

    def already_agrees?(state)
      WikiEdit.domain("bug").where(topic_id: state.topic_id).endorsing_since(state.edited_at).exists?(user_id: user.id)
    end

    def agree_classification
      Classify::Review.new(topic: topic, user: user).agree_if_needed!
    end

    def changes(state, values)
      diff = Seed.changes(current_values(state), values)
      Values::TEXT_FIELDS.each do |field|
        diff[field] = [ state[field], values[field] ] if values.key?(field) && state[field] != values[field]
      end
      diff
    end

    def apply(state, values, reverted: nil, agree_unchanged: true)
      diff = changes(state, values)
      return agree_unchanged ? agree(state) : nil if diff.empty?

      state.update!(values.symbolize_keys)
      edit = log("edit", diff, reverted:)
      BotTags.sync!(state.reload) if diff.key?("verdict") || diff.key?("impact") || diff.key?("summary")
      pin!
      agree_classification
      edit
    end

    def set_group(state, group, reverted: nil, endorse: false)
      group = group&.surviving
      raise Invalid, "A category can not hold threads, pick an area or a group" if group&.category?

      old_id = FeatureGroupTopic.find_by(topic_id: topic.id)&.feature_group_id
      if old_id == group&.id && reverted.nil?
        Classify::Review.new(topic: topic, user: user).set_node!(group)
        return state ? agree(state) : nil
      end

      edit = Classify::Review.new(topic: topic, user: user).set_node!(group, reverted:)
      agree(state) if endorse && state && !already_agrees?(state)
      edit
    rescue Classify::Review::Invalid => e
      raise Invalid, e.message
    end

    def add_link(other, relation: "same_bug", reverted: nil)
      raise Invalid, "Unknown link kind" unless TriageLink::RELATIONS.include?(relation)
      raise Invalid, "A thread can not be linked to itself" if other.id == topic.id
      unless other.merged_into_topic_id.nil? && BugState.exists?(topic_id: other.id) && Visibility.new(user).visible?(other.id)
        raise Invalid, "That thread can not be linked."
      end

      low, high = TriageLink.pair(topic.id, other.id)
      raise Invalid, "The threads are already linked" if TriageLink.exists?(topic_id: low, other_topic_id: high)

      WebDatabaseBudget.authorized do
        TriageDismissal.where(topic_id: low, other_topic_id: high).delete_all
        TriageLink.upsert_pair!(topic.id, other.id, evidence: "human", source: "human").update!(relation:)
        mirrored("link_add", other, reverted:, extra: { "relation" => relation })
      end
    end

    def remove_link(other, reverted: nil)
      raise Invalid, "A thread can not be unlinked from itself" if other.id == topic.id
      raise Invalid, "That thread can not be unlinked." unless Visibility.new(user).visible?(other.id)

      relation = link_with(other)&.relation
      raise Invalid, "The link was already removed" unless Triage::Dismissals.dismiss_link!(topic.id, other.id, by: user)

      mirrored("link_remove", other, reverted:, extra: relation && relation != "same_bug" ? { "relation" => relation } : {})
    end

    def set_link_relation(other, relation, reverted: nil)
      raise Invalid, "That thread can not be linked." unless Visibility.new(user).visible?(other.id)
      raise Invalid, "Unknown link kind" unless TriageLink::RELATIONS.include?(relation)

      link = link_with(other) || raise(Invalid, "The threads are not linked")
      old = link.relation
      raise Invalid, "The link is already of that kind" if old == relation

      link.update!(relation:)
      mirrored("link_relation", other, reverted:, extra: { "relation" => [ old, relation ] })
    end

    def dismiss_suggestion(other, reverted: nil)
      unless Suggestions.for(topic, Visibility.new(user)).any? { |s| s[:topic].id == other.id }
        raise Invalid, "That thread is not a suggestion"
      end

      Triage::Dismissals.dismiss_link!(topic.id, other.id, by: user)
      edit = log("suggestion_dismiss", { "other_topic_id" => other.id }, reverted:)
      pin! if edit
      edit
    end

    def restore_suggestion(other, edit)
      raise Invalid, "That thread can not be linked." unless Visibility.new(user).visible?(other.id)

      low, high = TriageLink.pair(topic.id, other.id)
      dismissal = TriageDismissal.find_by(topic_id: low, other_topic_id: high)
      unless dismissal && dismissal.dismissed_by_id == edit.user_id && dismissal.created_at <= edit.created_at
        raise Invalid, "Nothing to revert"
      end

      dismissal.destroy!
      log("suggestion_dismiss", { "other_topic_id" => other.id, "restored" => true }, reverted: edit.id)
    end

    def link_with(other)
      low, high = TriageLink.pair(topic.id, other.id)
      TriageLink.find_by(topic_id: low, other_topic_id: high)
    end

    def mirrored(kind, other, reverted:, extra: {})
      edit = log(kind, { "other_topic_id" => other.id }.merge(extra), reverted:)
      Log.record!(topic_id: other.id, kind: kind, user: user, endorses: false,
                  diff: { "other_topic_id" => topic.id }.merge(extra))
      pin! if edit
      edit
    end

    def revert(state, edit, other)
      raise Invalid, "The linked thread is gone" if edit.diff["other_topic_id"] && !other

      case edit.kind
      when "edit"
        raise Invalid, "This thread has no bug triage" unless state

        current = current_values(state)
        old = current.merge(edit.diff.slice(*FIELDS, *Values::TEXT_FIELDS).transform_values(&:first))
        values = normalize(old, old, known_values(state))
        raise Invalid, "Nothing to revert" if changes(state, values).empty?

        apply(state, values, reverted: edit.id)
      when "group"
        old_id = edit.diff.dig("feature_group_id", 0)
        group = old_id && FeatureGroup.find_by(id: old_id)&.surviving
        raise Invalid, "The old group is gone" if old_id && !group
        raise Invalid, "Nothing to revert" if FeatureGroupTopic.find_by(topic_id: topic.id)&.feature_group_id == group&.id

        set_group(state, group, reverted: edit.id)
      when "link_add"
        remove_link(other, reverted: edit.id)
      when "link_remove"
        add_link(other, relation: edit.diff["relation"] || "same_bug", reverted: edit.id)
      when "link_relation"
        set_link_relation(other, edit.diff.dig("relation", 0).to_s, reverted: edit.id)
      when "suggestion_dismiss"
        if edit.diff["restored"]
          dismiss_suggestion(other, reverted: edit.id)
        else
          restore_suggestion(other, edit)
        end
      end
    end

    def log(kind, diff, reverted: nil)
      Log.record!(topic_id: topic.id, kind: kind, user: user, diff: diff, reverted_edit_id: reverted)
    end

    def pin!
      membership = FeatureGroupTopic.find_or_initialize_by(topic_id: topic.id)
      membership.update!(source: "human") unless membership.human?
    end
  end
end
