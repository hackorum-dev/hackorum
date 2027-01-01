# frozen_string_literal: true

module ListMail
  # Decides what happens to a mail of the receiver mailbox, changes nothing itself.
  class Check
    Verdict = Data.define(:action, :reason, :lists, :trusted_author) do
      def initialize(action:, reason: nil, lists: [], trusted_author: false) = super
    end

    attr_reader :mode

    def self.from_env(env = ENV)
      new(mode: env["LIST_MAIL_CHECK"], keys: [ env["LIST_MARK_KEY"], env["LIST_MARK_KEY_PREVIOUS"] ])
    end

    def initialize(mode:, keys: [])
      @mode = mode.to_s
      @keys = keys.compact_blank
      raise ConfigError, "LIST_MAIL_CHECK has to be log or enforce" unless MODES.include?(@mode)
      raise ConfigError, "LIST_MAIL_CHECK=enforce needs LIST_MARK_KEY" if enforce? && @keys.empty?
    end

    def enforce? = mode == "enforce"
    def key? = @keys.any?

    # :import, :refuse, or :skip (stays where it is)
    def inbox(incoming)
      if (mark = find_mark(incoming))
        list = Delivery.list_for(mark.envelope_sender)
        return Verdict.new(action: :skip, reason: "other_list") unless list

        return Verdict.new(action: :import, lists: [ list ],
                           trusted_author: Author.trusted?(incoming, mark.dkim_domains))
      end

      delivered = Delivery.list_for(incoming.envelope_sender)
      lists = delivered ? [ delivered ] : incoming.claimed_lists
      return Verdict.new(action: :skip, reason: "no_list") if lists.empty?
      return Verdict.new(action: :skip, reason: delivered ? "archived_delivery" : "archived", lists: lists) if archived?(incoming, lists)

      Verdict.new(action: :refuse, reason: refuse_reason(incoming), lists: lists)
    end

    # :move (to the inbox), :refuse or :skip
    def junk(incoming)
      mark = find_mark(incoming)
      list = Delivery.list_for(mark ? mark.envelope_sender : incoming.envelope_sender)
      return Verdict.new(action: :skip, reason: mark ? "other_list" : "no_list") unless list
      return Verdict.new(action: :move, lists: [ list ]) if mark

      Verdict.new(action: :refuse, reason: refuse_reason(incoming), lists: [ list ])
    end

    private

    def find_mark(incoming)
      Mark.find(incoming.headers(Mark::HEADER), message_id: incoming.message_id, keys: @keys)
    end

    def refuse_reason(incoming)
      incoming.headers(Mark::HEADER).any? ? "bad_mark" : "no_mark"
    end

    def archived?(incoming, lists)
      message_id = MessageIdNormalizer.normalize(incoming.message_id)
      return false if message_id.blank?
      messages = OutgoingAttempt.messages(message_id).limit(2).to_a
      return false unless messages.one?

      message = messages.first
      !message.pending? && (lists.map(&:id) - message.mailing_list_ids).empty?
    end
  end
end
