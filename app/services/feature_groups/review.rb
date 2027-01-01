module FeatureGroups
  class Review
    class Stale < StandardError
      def initialize(msg = "This node was changed since you loaded it")
        super
      end
    end

    class Invalid < StandardError; end

    LEVELS = %w[category area feature].freeze
    ADMIN_ONLY = "Only admins can create or change a category".freeze
    PARENT_LEVEL = { "area" => "category", "feature" => "area" }.freeze

    attr_reader :user

    def initialize(user:)
      @user = user
    end

    def self.level_of(group)
      group.category? ? "category" : (group.area? ? "area" : "feature")
    end

    def create!(name:, level:, parent: nil, summary: nil)
      raise Invalid, "Pick a level" unless LEVELS.include?(level)

      raise Invalid, ADMIN_ONLY if level == "category" && !user.admin?

      problem = Wiki::Limits.nodes_problem(user)
      raise Invalid, problem if problem

      name = clean_name(name)
      summary = clean_summary(summary)
      parent = parent&.surviving
      check_parent!(level, parent)
      raise Invalid, "A node named #{name} already exists" if FeatureGroup.find_by_normalized_name(name)

      FeatureGroup.transaction do
        group = FeatureGroup.create!(name:, summary:, parent:, source: "human",
                                     category: level == "category", area: level == "area")
        log(group, "create", { "name" => name, "level" => level, "parent_id" => parent&.id })
        group.reload
      end
    rescue ActiveRecord::RecordInvalid => e
      raise Invalid, e.record.errors.full_messages.to_sentence
    end

    def update!(group, lock_version:, name: nil, summary: nil, parent: nil, level: nil)
      locked(group, lock_version) do |node|
        edits = apply(node, name:, summary:, parent: parent&.surviving, level:)
        edits.presence || [ agree(node) ]
      end
    end

    def agree!(group, lock_version:)
      locked(group, lock_version) { |node| agree(node) }
    end

    def revert!(edit, lock_version:)
      unless edit.domain == "tree" && edit.revertible? && edit.feature_group_id
        raise Invalid, "This change can not be reverted"
      end

      locked(edit.feature_group, lock_version) do |node|
        edits = case edit.kind
        when "rename" then apply(node, name: edit.diff.dig("name", 0), reverted: edit.id)
        when "summary" then apply(node, summary: edit.diff.dig("summary", 0).to_s, reverted: edit.id)
        else apply(node, parent: parent_for_revert(edit), level: edit.diff.dig("level", 0), reverted: edit.id)
        end
        raise Invalid, "Nothing to revert" if edits.empty?

        edits
      end
    end

    private

    def parent_for_revert(edit)
      id = edit.diff.dig("parent_id", 0)
      FeatureGroup.find_by(id: id)&.surviving || raise(Invalid, "The old parent is gone")
    end

    def locked(group, lock_version)
      FeatureGroup.transaction do
        node = FeatureGroup.lock.find(group.id)
        raise Invalid, "This node was merged away" if node.merged_into_id
        raise Stale if lock_version.nil? || lock_version.to_i != node.lock_version

        yield node
      end
    rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
      raise Stale
    rescue ActiveRecord::RecordInvalid => e
      raise Invalid, e.record.errors.full_messages.to_sentence
    end

    def clean_name(name)
      name = one_line(name)
      raise Invalid, "Give it a name" if name.blank?

      problem = AgentText.problem(name, Wiki::Limits::NAME, line: true)
      raise Invalid, "The name #{problem}" if problem

      name
    end

    def clean_summary(summary)
      summary = one_line(summary)
      problem = AgentText.problem(summary, Wiki::Limits::SUMMARY, line: true)
      raise Invalid, "The summary #{problem}" if problem

      summary.presence
    end

    def one_line(text) = text.to_s.strip.gsub(/\s+/, " ")

    def agree(node)
      already = WikiEdit.domain("tree").where(feature_group_id: node.id).endorsing_since(node.edited_at)
                        .exists?(user_id: user.id)
      raise Invalid, "You already agree with this version" if already

      log(node, "agree", {})
    end

    def apply(node, name: nil, summary: nil, parent: nil, level: nil, reverted: nil)
      edits = []
      old_level = self.class.level_of(node)
      old_parent = node.parent_id
      new_level = level.presence || old_level
      new_parent = parent || (new_level == old_level ? node.parent : nil)
      new_name = name.nil? || one_line(name) == one_line(node.name) ? node.name : clean_name(name)
      new_summary = summary.nil? || one_line(summary) == one_line(node.summary) ? node.summary : clean_summary(summary)

      renamed = new_name != node.name
      raise Invalid, ADMIN_ONLY if node.category? && !user.admin? && (renamed || new_summary != node.summary)

      if renamed
        other = FeatureGroup.find_by_normalized_name(new_name)
        raise Invalid, "A node named #{new_name} already exists" if other && other.id != node.id
      end
      moved = new_level != old_level || new_parent&.id != old_parent
      check_move!(node, old_level, new_level, new_parent) if moved

      return edits unless renamed || moved || new_summary != node.summary

      before = { name: node.name, summary: node.summary }
      attrs = { name: new_name, summary: new_summary, source: "human" }
      attrs.merge!(parent: new_parent, area: new_level == "area", category: new_level == "category") if moved
      node.update!(attrs)

      edits << log(node, "rename", { "name" => [ before[:name], new_name ] }, reverted:) if renamed
      edits << log(node, "summary", { "summary" => [ before[:summary], new_summary ] }, reverted:) if new_summary != before[:summary]
      if moved
        edits << log(node, "move", { "parent_id" => [ old_parent, new_parent&.id ], "level" => [ old_level, new_level ] },
                     reverted:)
      end
      edits
    end

    def check_parent!(level, parent)
      want = PARENT_LEVEL[level]
      if want.nil?
        raise Invalid, "A category has no parent" if parent
      elsif parent.nil? || parent.merged_into_id || self.class.level_of(parent) != want
        raise Invalid, "A #{level} needs #{want == 'area' ? 'an' : 'a'} #{want} as parent"
      end
    end

    def check_move!(node, old_level, new_level, new_parent)
      raise Invalid, "A category can not change level or move" if old_level == "category" || new_level == "category"

      ancestor = new_parent
      while ancestor
        raise Invalid, "A node can not move under itself or its own child" if ancestor.id == node.id

        ancestor = ancestor.parent
      end
      if new_level == "feature" && old_level == "area" && node.children.live.exists?
        raise Invalid, "An area with children can not become a feature"
      end

      check_parent!(new_level, new_parent)
    end

    def log(node, kind, diff, reverted: nil)
      Wiki::Log.record!(domain: "tree", feature_group_id: node.id, kind: kind, user: user, diff: diff,
                        reverted_edit_id: reverted)
    end
  end
end
