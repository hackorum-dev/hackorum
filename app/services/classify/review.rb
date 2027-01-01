module Classify
  class Review
    class Stale < StandardError
      def initialize(msg = "The classification was changed since you loaded it")
        super
      end
    end

    class Invalid < StandardError; end

    INCOMPLETE = "Pick a kind, size and feature".freeze

    attr_reader :topic, :user

    def initialize(topic:, user:)
      @topic = topic
      @user = user
    end

    def agree!(lock_version:)
      locked(lock_version, need_state: true) { |state| agree(state) }
    end

    def agree_if_needed!
      locked(nil) { |state| agree(state) if state && !already_agrees?(state) }
    end

    # new_feature: name and area of a feature to make, instead of a node
    def save!(lock_version:, attrs:, node: nil, new_feature: nil, agree_unchanged: true)
      node = node&.surviving
      raise Invalid, "A category can not hold threads, pick an area or a group" if node&.category?

      locked(lock_version) do |state|
        node = create_feature!(**new_feature) if new_feature
        state ? update(state, attrs, node, agree_unchanged:) : create(attrs, node)
      end
    end

    def take_llm!(lock_version:)
      locked(lock_version, need_state: true) do |state|
        run = state.classification_run
        raise Invalid, "No LLM run for this thread" unless run

        edit = apply(state, States.values_from_run(run))
        state.reload.update!(llm_differs: false)
        edit
      end
    end

    def revert!(edit, lock_version:)
      unless edit.domain == "classification" && edit.revertible? && edit.topic_id == topic.id
        raise Invalid, "This change can not be reverted"
      end

      locked(lock_version, need_state: edit.kind == "edit") { |state| revert(state, edit) }
    end

    def set_node!(node, reverted: nil)
      node = node&.surviving
      raise Invalid, "A category can not hold threads, pick an area or a group" if node&.category?

      locked(nil) { |state| move(state, node, reverted:) }
    end

    def create_feature!(name:, area:)
      raise Invalid, "Pick an area for the new feature" unless area&.area? && area.merged_into_id.nil?

      FeatureGroups::Review.new(user: user).create!(name:, level: "feature", parent: area)
    rescue FeatureGroups::Review::Invalid => e
      raise Invalid, e.message
    end

    private

    def locked(lock_version, need_state: false)
      ClassificationState.transaction do
        raise Stale unless Topic.hold_off_merges!([ topic.id ])

        state = ClassificationState.lock.find_by(topic_id: topic.id)
        raise Invalid, "This thread has no classification" if need_state && !state
        raise Stale if state && !lock_version.nil? && lock_version.to_i != state.lock_version

        yield state
      end
    rescue ActiveRecord::RecordNotUnique
      raise Stale
    end

    def already_agrees?(state)
      WikiEdit.domain("classification").where(topic_id: topic.id).endorsing_since(state.edited_at)
              .exists?(user_id: user.id)
    end

    def agree(state)
      raise Invalid, "You already agree with this version" if already_agrees?(state)

      edit = log("agree", {})
      pin! if edit
      edit
    end

    def create(attrs, node)
      raise Invalid, INCOMPLETE unless node && attrs.to_h.stringify_keys["kind"].present?

      values = normalize(attrs, {})
      state = ClassificationState.create!(topic_id: topic.id, **values.symbolize_keys)
      edit = log("edit", States.changes({}, values))
      move(state, node)
      write_note(state)
      pin!
      edit
    rescue ActiveRecord::RecordInvalid => e
      raise Invalid, e.record.errors.full_messages.to_sentence
    end

    def update(state, attrs, node, agree_unchanged:)
      values = normalize(attrs, state.slice(*States::FIELDS))
      edit = apply(state, values, agree_unchanged: false) if States.changes(state.slice(*States::FIELDS), values).any?
      moved = node && node.id != current_node_id ? move(state, node) : nil
      edit = moved || edit
      pin!
      return edit if edit

      agree_unchanged ? agree(state) : nil
    end

    def current_node_id
      FeatureGroupTopic.find_by(topic_id: topic.id)&.feature_group_id
    end

    def normalize(attrs, base)
      values = base.to_h.stringify_keys.merge(attrs.to_h.stringify_keys.slice(*States::FIELDS))
      kind = values["kind"]
      raise Invalid, INCOMPLETE unless KIND_TAGS.include?(kind)

      if SIZED_KINDS.include?(kind)
        raise Invalid, INCOMPLETE unless SIZE_TAGS.include?(values["size"])

        { "kind" => kind, "size" => values["size"], "enhancement" => bool(values["enhancement"]), "not_a_bug" => false }
      else
        { "kind" => kind, "size" => nil, "enhancement" => nil,
          "not_a_bug" => kind == "bug" && bool(values["not_a_bug"]) }
      end
    end

    def bool(value)
      ActiveModel::Type::Boolean.new.cast(value) == true
    end

    def apply(state, values, reverted: nil, agree_unchanged: true)
      diff = States.changes(state.slice(*States::FIELDS), values)
      return agree_unchanged ? agree(state) : nil if diff.empty?

      state.update!(values.symbolize_keys)
      edit = log("edit", diff, reverted:)
      write_note(state.reload)
      refresh_groups([ current_node_id ])
      pin!
      edit
    end

    def move(state, node, reverted: nil)
      membership = FeatureGroupTopic.find_or_initialize_by(topic_id: topic.id)
      old_id = membership.feature_group_id
      membership.update!(feature_group: node, source: "human")
      refresh_groups([ old_id, node&.id ])
      return nil if old_id == node&.id && reverted.nil?

      log("group", { "feature_group_id" => [ old_id, node&.id ] }, reverted:)
    end

    def revert(state, edit)
      case edit.kind
      when "edit"
        old = state.slice(*States::FIELDS).merge(edit.diff.slice(*States::FIELDS).transform_values(&:first))
        values = normalize(old, old)
        raise Invalid, "Nothing to revert" if States.changes(state.slice(*States::FIELDS), values).empty?

        apply(state, values, reverted: edit.id)
      when "group"
        old_id = edit.diff.dig("feature_group_id", 0)
        node = old_id && FeatureGroup.find_by(id: old_id)&.surviving
        raise Invalid, "The old group is gone" if old_id && !node
        raise Invalid, "Nothing to revert" if current_node_id == node&.id

        move(state, node, reverted: edit.id)
      end
    end

    def write_note(state)
      BotNote.new(topic).write_state!(state)
    end

    def refresh_groups(ids)
      WebDatabaseBudget.authorized { FeatureGroups::Versions.refresh_isolated!(ids.compact) }
    end

    def log(kind, diff, reverted: nil)
      Wiki::Log.record!(domain: "classification", topic_id: topic.id, kind: kind, user: user, diff: diff,
                        reverted_edit_id: reverted)
    end

    def pin!
      membership = FeatureGroupTopic.find_or_initialize_by(topic_id: topic.id)
      membership.update!(source: "human") unless membership.human?
    end
  end
end
