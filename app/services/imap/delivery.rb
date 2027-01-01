module Imap
  class Delivery
    Result = Data.define(:action, :counter, :expected, :message)
    class Missing < StandardError; end
    class Invalid < StandardError; end

    def initialize(client, check, ingestor, logger)
      @client, @check, @ingestor, @logger = client, check, ingestor, logger
    end

    def process(record)
      junk = record.folder == ListMail::JUNK
      raw = junk ? @client.uid_peek(record.uid, "HEADER")&.fetch(:raw) : @client.uid_fetch_rfc822(record.uid)
      raise Missing unless raw

      record.update!(stage: "check")
      incoming = ListMail::IncomingMail.new(raw)
      verdict = check(incoming, junk)
      expected = verdict&.action == :import ? verdict.lists.first : nil
      raise Invalid if record.expected_list_id && expected&.id != record.expected_list_id

      if @check.enforce?
        action = verdict.action
        lists = verdict.lists
        trusted = verdict.trusted_author
      else
        lists = junk ? [] : incoming.addressed_lists
        action = lists.empty? ? :skip : :import
        trusted = true
        counter = trial_count(verdict, lists, junk)
      end
      if counter || action != :import
        @logger.warn(event: "list_mail", uid: record.uid, mode: @check.mode, action: action,
                     reason: verdict&.reason, counter: counter)
      end

      record.update!(stage: action.to_s)
      case action
      when :move, :refuse
        destination = action == :move ? record.imap_sync_state.mailbox_label : ListMail::REFUSED
        raise Missing unless @client.move(record.uid, destination)
      end

      Message.transaction(requires_new: true) do
        if action == :import
          raise Invalid unless incoming.message_id.present?
          verified = expected if verdict&.trusted_author && lists.include?(expected)
          message = @ingestor.ingest_raw(raw, mailing_list: lists.first, trust_date: true, trusted_author: trusted,
                                        verified_list: verified, imap: true)
          raise Invalid unless message
          lists.drop(1).each { |list| MessageMailingList.find_or_create_by!(message: message, mailing_list: list) }
        end
        if expected && !@check.enforce?
          existing = message || OutgoingAttempt.messages(incoming.message_id).limit(2).to_a.presence&.sole
          action = :missed unless existing&.mailing_list_ids&.include?(expected.id)
        end
        action = :check_failed unless verdict
        yield Result.new(action, counter, expected, message)
      end
    end

    private

    def check(incoming, junk)
      junk ? @check.junk(incoming) : @check.inbox(incoming)
    rescue *ImapIdleRunner::TRANSIENT_ERRORS
      raise
    rescue StandardError
      raise if junk || @check.enforce?
      @logger.error(event: "list_mail_trial_error")
      nil
    end

    def trial_count(verdict, lists, junk)
      return unless verdict
      if junk
        return if verdict.lists.empty?
        return verdict.action == :move ? "junk_marked" : "junk_unmarked"
      end
      return "refused" if verdict.action == :refuse
      return "archived_unmarked" if verdict.reason == "archived_delivery"
      return unless verdict.action == :import
      return "marked_not_imported" if lists.empty?
      "untrusted_author" unless verdict.trusted_author
    end
  end
end
