module ListMail
  class EchoCheck
    def initialize(client: Imap::Client.new(mailbox: "INBOX"), check: Check.from_env)
      @client = client
      @check = check
    end

    def run
      return fail_check(:staging) if Hackorum.staging?
      return fail_check(:key) unless @check.key?

      sends = Message.sent.where(sent_at: 30.days.ago..Time.current).includes(:sender, :reply_to, :mailing_lists).to_a
      targets = sends.group_by { |message| MessageIdNormalizer.normalize(message.message_id) }
      results = sends.to_h { |message| [ message.id, Set.new ] }
      checked = 0

      return report(results, checked) if sends.empty?

      @client.connect!(read_only: true)
      @client.each_message_id do |uid, header|
        checked += 1
        id = MessageIdNormalizer.normalize(IncomingMail.new(header).message_id)
        next if id.empty? || !targets.key?(id)

        raw = @client.uid_fetch_rfc822(uid) or raise IOError
        incoming = IncomingMail.new(raw)
        raise IOError unless MessageIdNormalizer.normalize(incoming.message_id) == id
        targets.fetch(id).each do |message|
          reasons = compare(message, incoming, id)
          results.fetch(message.id).merge(reasons.empty? ? [ :matched ] : reasons)
        end
      end

      report(results, checked)
    ensure
      @client.disconnect!
    end

    private

    def compare(message, incoming, id)
      return [ :ambiguous ] unless Message.where(message_id: [ id, "<#{id}>" ]).pluck(:id) == [ message.id ]

      verdict = @check.inbox(incoming)
      return [ :mark ] unless verdict.action == :import
      return [ :author ] unless verdict.trusted_author
      list = verdict.lists.sole
      return [ :list ] unless message.mailing_lists.include?(list) && (@check.enforce? || incoming.addressed_lists.include?(list))
      return [ :recipient ] unless recipient?(message, list)
      return [ :sender ] unless incoming.from_addresses.sole.casecmp?(message.sender.email)

      parent = MessageIdNormalizer.normalize(message.reply_to_message_id)
      return [ :parent ] unless parent.present? && message.reply_to&.topic_id == message.topic_id &&
        parent == MessageIdNormalizer.normalize(incoming.mail.in_reply_to)
      return [ :date ] unless valid_date?(incoming, message.sent_at)

      expected = Outgoing::EchoContent.legacy(message)
      actual = Outgoing::EchoContent.from_mail(incoming.mail, MailParts.new(incoming.mail))
      Outgoing::EchoContent.differences(expected, actual)
    end

    def recipient?(message, list)
      return false if list.post_address.blank? || message.sent_to_address.blank?

      Mail::AddressList.new(message.sent_to_address).addresses.any? { |a| a.address.casecmp?(list.post_address) }
    rescue Mail::Field::ParseError
      false
    end

    def valid_date?(incoming, sent_at)
      dates = incoming.headers("Date")
      return false unless dates.one?

      parsed = Date._rfc2822(dates.first.gsub(/\([^()]*\)/, "").strip)
      return false unless parsed[:offset] && parsed[:offset].abs < 24.hours
      return false if parsed[:zone].match?(/[6-9]\d\z/)

      date = incoming.mail.date
      date.respond_to?(:utc) && date.utc_offset == parsed[:offset] && (date.utc - sent_at).abs <= 24.hours
    end

    def fail_check(reason)
      puts reason
      false
    end

    def report(results, checked)
      results.each do |id, reasons|
        reasons << :missing if reasons.empty?
        puts "id=#{id} #{reasons.to_a.sort.join(' ')}"
      end
      counts = results.values.flat_map(&:to_a).tally
      matched = counts.delete(:matched) || 0
      puts [ "sends=#{results.size}", "checked=#{checked}", "matched=#{matched}",
             *counts.sort.map { |reason, count| "#{reason}=#{count}" } ].join(" ")
      matched.positive?
    end
  end
end
