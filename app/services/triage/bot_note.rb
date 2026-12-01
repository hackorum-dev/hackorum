module Triage
  class BotNote
    MAX_TEXT = 1500
    EMPTY_TEXT = "No summary.".freeze

    def self.tags_by_topic(topic_ids)
      bot_id = Triage.bot_user_id
      return {} unless bot_id

      rows = NoteTag.joins(:note)
                    .merge(Note.global_visible.where(author_id: bot_id, topic_id: topic_ids))
                    .order("notes.id", "note_tags.id")
                    .pluck("notes.topic_id", "note_tags.tag")
      rows.each_with_object({}) { |(topic_id, tag), h| (h[topic_id] ||= []) << tag }
    end

    def self.plain(text)
      out = text.to_s.dup
      loop do
        changed = out.gsub!(Note::TAG_PATTERN) { |m| m.sub("#", "") }
        changed = out.gsub!(Note::MENTION_PATTERN) { |m| m.sub("@", "") } || changed
        break unless changed
      end
      out = out.lines.map(&:rstrip).join("\n").gsub(/\n{3,}/, "\n\n").strip
      out = cut(out) if out.size > MAX_TEXT
      out.empty? ? EMPTY_TEXT : out
    end

    def self.cut(text)
      head = text[0, MAX_TEXT + 1]
      pos = head.rindex("\n")
      (pos && pos.positive? ? head[0, pos] : text[0, MAX_TEXT]).rstrip.strip
    end
    private_class_method :cut

    def initialize(topic)
      @topic = topic
    end

    def note
      Note.where(topic: @topic, global: true, author_id: bot.id).order(:id).last
    end

    def locked?
      current = note
      return false unless current
      current.deleted_at.present? || (current.last_editor_id.present? && current.last_editor_id != bot.id)
    end

    def tags
      current = note
      return [] unless current
      current.note_tags.order(:id).pluck(:tag)
    end

    def write!(tags:, text:)
      unknown = tags - Triage::TAGS
      raise ArgumentError, "unknown tags: #{unknown.join(', ')}" if unknown.any?
      raise ArgumentError, "no tags" if tags.empty?
      return :locked if locked?

      sorted = Triage::TAGS & tags
      body = "#{([ '@global' ] + sorted.map { |t| "##{t}" }).join(' ')}\n#{self.class.plain(text)}"
      builder = NoteBuilder.new(author: bot)
      current = note
      if current.nil?
        builder.create!(topic: @topic, body:)
        :created
      elsif current.body == body
        :unchanged
      else
        builder.update!(note: current, body:)
        :updated
      end
    end

    private

    def bot
      @bot ||= Triage.bot_user
    end
  end
end
