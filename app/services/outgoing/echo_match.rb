module Outgoing
  class EchoMatch
    def initialize(incoming, parts, list)
      @incoming, @parts, @list = incoming, parts, list
      @parent = MessageIdNormalizer.normalize(incoming.mail.in_reply_to)
      @sender = incoming.from_addresses.sole.downcase
    end

    # Topic merges take the topic locks before moving the messages.
    def self.lock_messages(scope)
      loop do
        messages = Topic.transaction(requires_new: true) do
          ids = Topic.where(id: scope.select(:topic_id)).order(:id).lock("FOR KEY SHARE").ids
          # A merge may have moved the messages while we waited. Release the old locks first.
          raise ActiveRecord::Rollback if Message.uncached { (scope.distinct.pluck(:topic_id) - ids).any? }
          # Note and draft inserts can check the message and topic keys in either order.
          scope.order(:id).lock("FOR NO KEY UPDATE").to_a
        end
        return messages if messages
      end
    end

    def exact?(message)
      matches?(message, exact: true)
    end

    def rewrite
      return if @parent.empty? || !@incoming.mail.date.respond_to?(:utc)

      date = @incoming.mail.date.utc
      window = (date - 24.hours)..(date + 24.hours)
      candidates = Message.pending.where(sent_at: window, reply_to_message_id: [ @parent, "<#{@parent}>" ])
      matches = self.class.lock_messages(candidates).select { |message| matches?(message, exact: false) }
      return unless matches.one?

      message = matches.first
      original = MessageIdNormalizer.normalize(message.message_id)
      return if original.empty? || OutgoingAttempt.messages(original).many?

      others = OutgoingAttempt.where(returned_at: nil, submitted_at: window, sender: @sender, in_reply_to: @parent)
                              .where.not(rfc_message_id: original)
      message unless others.any? { |attempt| matches_attempt?(attempt, competitor: true) }
    end

    def matches_attempt?(attempt, wrapping: true, competitor: false)
      attempt.submitted_at && attempt.sender == @sender && @list.post_address.present? &&
        attempt.recipients&.include?(@list.post_address.downcase) && @parent.present? &&
        @parent == attempt.in_reply_to && Message.exists?(attempt.parent_id) &&
        @incoming.within_send_window?(attempt.submitted_at) &&
        EchoContent.differences(wrapping ? EchoContent.for_attempt(attempt) : attempt.content, actual,
                                wrapping: wrapping, competitor: competitor).empty?
    end

    def resolve!(message)
      original = MessageIdNormalizer.normalize(message.message_id)
      attempts = OutgoingAttempt.for_id(original)
      # Keep the submitted values for preflight, including on legacy sends.
      unless attempts.exists?(message_id: message.id)
        attempts.create!(message_id: message.id, content: @expected)
      end
      OutgoingAttempt.settle!(original)
    end

    def self.recipient?(message, list)
      return false if list.post_address.blank? || message.sent_to_address.blank?

      Mail::AddressList.new(message.sent_to_address).addresses.any? { |a| a.address.casecmp?(list.post_address) }
    rescue Mail::Field::ParseError
      false
    end

    private

    def actual
      @actual ||= EchoContent.from_mail(@incoming.mail, @parts)
    end

    def matches?(message, exact:)
      return false unless message.sent_at && @incoming.within_send_window?(message.sent_at)
      return false unless @parent.present? && @parent == MessageIdNormalizer.normalize(message.reply_to_message_id)
      return false unless message.sender.email.casecmp?(@sender) && message.reply_to&.topic_id == message.topic_id
      return false unless self.class.recipient?(message, @list)

      expected = EchoContent.expected(message)
      differences = EchoContent.differences(expected, actual)
      return false unless differences.empty? || (exact && (differences - [ :subject, :text ]).empty?)
      return false unless message.attachments.size == @parts.files.size

      @expected = expected
      true
    end
  end
end
