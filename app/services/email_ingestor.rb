# frozen_string_literal: true

class EmailIngestor
  class PendingConflict < StandardError; end

  def ingest_raw(...)
    OutgoingAttempt.synchronize { ingest(...) }
  end

  def repair!(message, incoming, parts, date)
    @parts = parts
    %i[to cc].each do |key|
      @nul ||= SecureRandom.hex if incoming.mail[key]&.unparsed_value&.include?("\0")
      MailParts.clean_field(incoming.mail, key, nul: @nul.to_s)
    end
    correct(message, incoming, parts.archive_body, date, historical: true)
    TopicLinks.sync_mentions!([ message.id ], preserve: true, at: date)
  end

  private

  # trusted_author: false for a From address that nothing proves. The mail then changes nothing for its owner.
  def ingest(raw_message, mailing_list:, fallback_threading: false, trust_date: false, update_existing: [],
             trusted_author: true, verified_list: nil, imap: false)
    incoming = ListMail::IncomingMail.new(raw_message)
    m = incoming.mail
    message_id = clean_reference(incoming.message_id)
    return if message_id.blank?

    now = Time.current
    date = trust_date ? m.date : sanitize_email_date(m.date, m[:date], message_id)
    sent_at = date.respond_to?(:utc) && date.utc < now ? date : now
    sent_at = nil if !trust_date && date.nil?
    # Keep NUL visible until we can distinguish mailboxes from display names.
    @nul = nil
    %i[from to cc].each do |key|
      @nul ||= SecureRandom.hex if m[key]&.unparsed_value&.include?("\0")
      MailParts.clean_field(m, key, nul: @nul.to_s)
    end
    MailParts.clean_field(m, :subject)
    @parts = MailParts.new(m)
    raise ArgumentError, "invalid sender" if trust_date && extract_from_emails(m).empty?

    body = @parts.archive_body
    reply_to_message_id = m.in_reply_to ? clean_reference(m.in_reply_to) : nil

    echo = Outgoing::EchoMatch.new(incoming, @parts, verified_list) if verified_list
    OutgoingAttempt.lock_owners(message_id) if echo
    existing_message = Outgoing::EchoMatch.lock_messages(OutgoingAttempt.messages(message_id)).to_a.presence&.sole
    if existing_message&.pending?
      raise PendingConflict unless echo&.exact?(existing_message)
      return confirm(existing_message, incoming, echo, message_id, body, sent_at, mailing_list)
    end
    if existing_message
      update_existing_message(existing_message, body: body, sent_at: sent_at,
                              reply_to_message_id: reply_to_message_id, update_existing: update_existing)
      associate_mailing_list(existing_message, mailing_list)
      OutgoingAttempt.record_return!(message_id, echo) if echo
      return existing_message
    end

    reserved = OutgoingAttempt.for_id(message_id).exists?
    if !reserved && (pending = echo&.rewrite)
      return confirm(pending, incoming, echo, message_id, body, sent_at, mailing_list)
    end

    begin
      # Roll back provisional aliases and topic if another copy wins the insert.
      msg, recipients = Message.transaction(requires_new: true) do
        import_log = ""

        from = build_from_aliases(m, sent_at, keep_names: !trusted_author)
        to = create_users(m[:to], sent_at, keep_names: !trusted_author)
        cc = create_users(m[:cc], sent_at, keep_names: !trusted_author)

        subject = MailParts.text(m.subject).presence || "No title"

        reply_to_msg, import_log = resolve_threading(m, reply_to_message_id, import_log)
        if fallback_threading && reply_to_msg.nil? && subject.present? && subject.match?(/\A\s*(re|aw|fwd):/i)
          reply_to_msg = fallback_thread_lookup(subject, message_id: message_id, references: m.references, sent_at: sent_at, mailing_list: mailing_list)
          import_log = [ import_log, "Resolved by subject fallback" ].reject(&:blank?).join(" | ") if reply_to_msg
        end

        topic = reply_to_msg ? reply_to_msg.topic : Topic.create!(
          creator: from[0],
          creator_person_id: from[0].person_id,
          title: subject,
          created_at: sent_at
        )
        import_log = nil if import_log == ""

        # the parent's thread may have been merged since it was read
        topic = topic.reload(lock: "FOR KEY SHARE").final_topic if reply_to_msg
        message = Message.create!(
          topic: topic,
          sender: from[0],
          sender_person_id: from[0].person_id,
          reply_to: reply_to_msg,
          reply_to_message_id: reply_to_message_id,
          subject: subject,
          body: body, body_search_length: search_length(body),
          created_at: sent_at,
          message_id: message_id,
          import_log: import_log,
          trusted_author: trusted_author
        )
        [ message, to + cc ]
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
      raise unless message_id && (e.is_a?(ActiveRecord::RecordNotUnique) || e.message.include?("Message has already been taken"))
      existing_message = OutgoingAttempt.messages(message_id).sole
      raise PendingConflict if existing_message.pending?
      associate_mailing_list(existing_message, mailing_list)
      OutgoingAttempt.record_return!(message_id, echo) if echo
      return existing_message
    end

    FeedEvents::Recorder.message_received(msg)

    associate_mailing_list(msg, mailing_list)

    update_default_alias_for_person(msg.sender) if trusted_author || unnamed_person?(msg.sender.person)

    add_mentions(msg, recipients.uniq(&:id))

    @parts.save_to(msg)
    if @parts.fallback
      msg.update_column(:import_log, [ msg.import_log, "Unknown transfer encoding" ].compact.join(" | "))
    end

    MessageActivityBuilder.new(msg, trusted_author: trusted_author).process!

    OrphanReplyLinker.adopt_for(msg)
    TopicLinks.sync_mentions!([ msg.id ])
    OutgoingAttempt.record_return!(message_id, echo) if reserved && echo
    if imap
      reason = if reserved
        "reserved"
      elsif echo
        "unmatched"
      else
        "unverified"
      end
      MailEchoReport.record(msg, incoming, reason)
    end

    msg
  end

  def confirm(message, incoming, echo, id, body, date, list)
    echo.resolve!(message)
    MailRepair.create!(message_id: message.id, outcome: "confirmed")
    message.update_columns(message_id: id, state: Message::STATE_SENT)
    associate_mailing_list(message, list)
    correct(message, incoming, body, date, historical: false)
    OrphanReplyLinker.adopt_for(message)
    TopicLinks.sync_mentions!([ message.id ], preserve: true)
    ActiveSupport::Notifications.instrument("outgoing.echo.matched",
      message_id: id, pending_age_seconds: (Time.current - message.sent_at).to_i)
    message
  end

  def correct(message, incoming, body, date, historical:)
    old_date = message.created_at
    mail = incoming.mail
    message.update_columns(created_at: date,
                           subject: MailParts.text(mail.subject).presence || "No title",
                           body: body, body_search_length: search_length(body))
    files = message.attachments.order(:id).lock.to_a
    raise PendingConflict unless files.size == @parts.files.size
    files.zip(@parts.files) do |attachment, file|
      bytes = @parts.decode(file.part, binary: true)
      attachment.update_columns(file_name: file.name, content_type: file.type,
                                body: Base64.encode64(bytes), byte_size: bytes.bytesize)
    end
    message.recompute_patch_submission!(record: !historical)
    message.recompute_patch_paths!
    message.topic.update_column(:has_attachments, true) if files.any? && !message.topic.has_attachments?
    recipients = create_users(mail[:to], date, keep_names: true) + create_users(mail[:cc], date, keep_names: true)
    add_mentions(message, recipients.uniq(&:id) - message.mentioned_aliases.to_a)
    Outgoing::Correction.refresh!(message, old_date)
  end

  def associate_mailing_list(message, mailing_list)
    MessageMailingList.find_or_create_by!(message: message, mailing_list: mailing_list)
  end

  def update_existing_message(message, body:, sent_at:, reply_to_message_id:, update_existing:)
    return if update_existing.empty?

    updates = {}
    if update_existing.include?(:body) && message.body != body
      updates.merge!(body: body, body_search_length: search_length(body))
      if @parts.fallback && !message.import_log.to_s.include?("Unknown transfer encoding")
        updates[:import_log] = [ message.import_log, "Unknown transfer encoding" ].compact.join(" | ")
      end
    end

    date_changed = update_existing.include?(:date) && sent_at && message.created_at != sent_at

    if date_changed
      updates[:created_at] = sent_at

      # Update topic date if this is the first message
      topic = message.topic
      if topic && topic.messages.order(:created_at).first&.id == message.id
        topic.update_columns(created_at: sent_at)
      end
    end

    if update_existing.include?(:reply_to_message_id) && reply_to_message_id
      updates[:reply_to_message_id] = reply_to_message_id
    end

    message.update_columns(updates) if updates.any?
    message.recompute_patch_paths! if updates.key?(:body)
    resync_activity_after_date_change(message) if date_changed
    FeedEvents::Recorder.message_redated(message) if date_changed
  end

  # created_at carries the mail Date:, so correcting it moves the message within
  # the thread. The counter callbacks only run on create/destroy, so the cached
  # latest-activity timestamps have to be recomputed here.
  def resync_activity_after_date_change(message)
    topic = message.topic
    return unless topic

    topic.resync_last_message!

    participant = TopicParticipant.find_by(topic_id: topic.id, person_id: message.sender_person_id)
    return unless participant

    stats = topic.messages.where(sender_person_id: message.sender_person_id)
                 .pick(Arel.sql("MIN(created_at), MAX(created_at)"))
    return unless stats

    participant.update_columns(first_message_at: stats[0], last_message_at: stats[1])
  end

  def search_length(body)
    return if body.bytesize < 64.kilobytes

    length = body.length
    loop do
      begin
        Message.transaction(requires_new: true) do
          bind = ActiveRecord::Relation::QueryAttribute.new("body", body.first(length), ActiveRecord::Type::Text.new)
          Message.connection.select_value("SELECT length(to_tsvector('english', $1))", "Body search", [ bind ])
        end
        return length == body.length ? nil : length
      rescue ActiveRecord::StatementInvalid => e
        raise unless e.cause.is_a?(PG::ProgramLimitExceeded) && length > 0
        length /= 2
      end
    end
  end

  def display_name(value)
    name = MailParts.text(value)
    name.gsub!(@nul, "") if @nul
    name.strip.byteslice(0, 1024).scrub("")
  end

  def build_from_aliases(m, sent_at, keep_names: false)
    from = create_users(m[:from], sent_at, 1, keep_names: keep_names)
    return from if from.any?

    name = display_name(Mail::Encodings.value_decode(MailParts.text(m[:from]&.unparsed_value))).presence || "Unknown User"
    email = "#{name.downcase.gsub(/[^a-z0-9]/, '_')}@unknown.user"
    email = "unknown@unknown.user" if email.bytesize > 320
    person = Person.find_or_create_by_email(email)
    [ Alias.find_or_create_by!(email: email, name: name) do |a|
      a.created_at = sent_at
      a.person_id = person.id
    end ]
  end

  # Prefer the same bare ID the ordinary importer used before pending IDs were normalized.
  def find_parent(id)
    OutgoingAttempt.messages(id).min_by { |message| message.message_id == id ? 0 : 1 }
  end

  def resolve_threading(m, reply_to_message_id, import_log)
    reply_to_msg = nil

    if reply_to_message_id
      reply_to_msg = find_parent(reply_to_message_id)
      import_log += "Reply to msg id not found: #{reply_to_message_id}" unless reply_to_msg
    end

    if m.references && reply_to_msg.nil?
      references = m.references
      references = [] unless references
      references = [ references ] if references.is_a?(String)
      # nearest ancestor first
      references.reverse_each do |ref|
        reply_to_msg = find_parent(clean_reference(ref))
        break if reply_to_msg
        import_log += "Reference msg id not found: #{clean_reference(ref)}" unless reply_to_msg
      end
    end

    [ reply_to_msg, import_log ]
  end

  # keep_names: a new alias must not become the shown name of a person without a default one
  def create_users(fields, created_at, limit = nil, keep_names: false)
    return [] unless fields
    pairs = address_pairs(fields)
    addresses = pairs.map(&:first)
    display_names = pairs.map(&:last)
    users = []
    count = 0
    addresses.each_index do |idx|
      break if limit && count >= limit
      name_or_alias = display_names[idx]
      name_or_alias = display_name(name_or_alias)
      name_or_alias = "Noname" if name_or_alias.blank?
      email = addresses[idx]
      next unless usable_address?(email)
      count += 1
      person = Person.find_or_create_by_email(email)
      Person.attach_alias_group!(email, person: person)
      u = Alias.find_by(email: email, name: name_or_alias)
      if u
        u.update_columns(person_id: person.id) if u.person_id.nil?
      else
        newest = person.aliases.maximum(:created_at) if keep_names
        alias_created_at = newest ? [ created_at, newest + 1.second ].compact.max : created_at
        u = Alias.create!(email: email, name: name_or_alias, created_at: alias_created_at, person_id: person.id)
      end
      users << u
    end
    users
  end

  def clean_reference(ref)
    id = MessageIdNormalizer.normalize(ref)
    raise ArgumentError, "oversized message id" if id.bytesize > 16.kilobytes
    id
  end

  def usable_address?(address)
    return false if @nul && address.to_s.include?(@nul)
    address.present? && address.bytesize <= 320 && address.valid_encoding? && !address.b.include?("\uFFFD".b) &&
      address.match?(/\A(?:"(?:[^"\\\x00]|\\.)+"|[^@\s\x00]+)@[^@\s\x00]+\z/)
  end

  def address_pairs(field)
    return [] unless field
    if field.respond_to?(:addresses)
      names = field.respond_to?(:display_names) ? Array(field.display_names) : []
      return field.addresses.each_with_index.map { |address, i| [ address, names[i] ] }
    end

    # Recover only explicit mailboxes when the display phrase cannot be parsed.
    value = field.unparsed_value.to_s
    pairs = []
    offset = 0
    value.to_enum(:scan, /<([^<>]+)>/).each do
      match = Regexp.last_match
      candidate = match[1].strip
      begin
        address = Mail::Address.new(candidate).address
        if address == candidate && usable_address?(address)
          name = value[offset...match.begin(0)].sub(/\A[\s,>]+/, "").sub(/[\s<]+\z/, "")
          pairs << [ address, Mail::Encodings.value_decode(name) ]
        end
      rescue Mail::Field::ParseError
        nil
      end
      offset = match.end(0)
    end
    pairs
  end

  def extract_from_emails(mail)
    address_pairs(mail[:from]).map(&:first).select { |a| usable_address?(a) }.first(1).map(&:downcase)
  end

  def unnamed_person?(person)
    person && person.default_alias_id.nil? && !person.aliases.many?
  end

  def update_default_alias_for_person(alias_record)
    return unless alias_record&.person
    person = alias_record.person

    current = person.default_alias

    # For persons with users, only replace a default that is no real name
    # (Noname, a bare address) with a better one of the same address
    if person.user.present?
      return unless current && alias_record.name_rank > current.name_rank
      make_default(person, alias_record)
      return
    end

    # For persons without users, use best alias by sender_count
    # If no default yet, or a real name replaces an address or Noname, switch
    if current.nil? || alias_record.name_rank > current.name_rank
      make_default(person, alias_record)
      return
    end

    # Same kind of name: prefer higher sender_count
    # Note: sender_count may not be updated yet (counter_cache happens after commit)
    # So we compare by checking if current has any messages
    if alias_record.name_rank == current.name_rank && current.name_rank.positive?
      # Keep the one with more messages - current wins ties
      # Since counter isn't updated yet, reload to get accurate count
      current_count = current.sender_count
      # New alias just sent a message, so its effective count is sender_count + 1
      new_effective_count = alias_record.sender_count + 1
      if new_effective_count > current_count
        make_default(person, alias_record)
      end
    end
  end

  # the person can get an account meanwhile
  def make_default(person, alias_record)
    # no FOR UPDATE: another import can hold a key share lock on the person for its message
    person.with_lock("FOR NO KEY UPDATE") do
      next if User.exists?(person_id: person.id) && !alias_record.same_address?(person.default_alias)

      person.update_columns(default_alias_id: alias_record.id)
    end
  end

  def fallback_thread_lookup(subject, message_id:, references:, sent_at:, mailing_list: nil)
    normalized_subject = subject.to_s.strip
    return nil if normalized_subject.blank?

    reference_time = sent_at || Time.current
    window_start = reference_time - 30.days
    window_end = reference_time + 1.day

    target_variant = normalize_subject_for_threading(normalized_subject)

    candidates = Message.where(created_at: window_start..window_end)
    if mailing_list
      candidates = candidates.joins(:message_mailing_lists)
                             .where(message_mailing_lists: { mailing_list_id: mailing_list.id })
    end
    candidates = candidates.order(created_at: :desc).limit(300).to_a

    matched = candidates.select do |msg|
      normalize_subject_for_threading(msg.subject) == target_variant
    end

    return nil if matched.empty?

    target_ids = [ message_id, *(references || []) ].compact.map { |ref| clean_reference(ref) }.reject(&:blank?)
    return matched.first if target_ids.empty?

    matched.find do |msg|
      mid = msg.message_id.to_s
      target_ids.any? { |tid| similarity(mid, tid) >= 0.7 }
    end || matched.first
  end

  def normalize_subject_for_threading(subject)
    s = subject.to_s.downcase.strip
    s = s.gsub(/\[[^\]]+\]\s*/, " ")          # drop list tags like [HACKERS]
    s = s.gsub(/(\s*(re|aw|fwd):\s*)+/i, " ") # drop any re/aw/fwd prefixes wherever they appear
    s = s.gsub(/\(fwd\)/i, " ")               # drop inline fwd markers
    s.squeeze(" ").strip
  end

  def similarity(a, b)
    return 0.0 if a.blank? || b.blank?
    max_len = [ a.length, b.length ].max
    return 1.0 if max_len.zero?
    dist = a.levenshtein_distance(b)
    1.0 - (dist.to_f / max_len)
  rescue NoMethodError
    a == b ? 1.0 : 0.0
  end

  def add_mentions(msg, users)
    users.each do |usr|
      next if usr.email.end_with?("postgresql.org")
      Mention.create!(message: msg, alias: usr, person_id: usr.person_id)
    end
  end

  def sanitize_email_date(mail_date, mail_date_header, message_id)
    return mail_date if mail_date.nil?

    unless mail_date.respond_to?(:utc)
      begin
        mail_date = Time.parse(mail_date.to_s)
      rescue ArgumentError, TypeError
        return Time.parse("2000-01-01 00:00:00 UTC")
      end
    end

    current_time_utc = Time.now.utc
    mail_date_utc = mail_date.utc
    min_valid_date = Time.parse("1996-01-01 00:00:00 UTC")
    future_tolerance = 24 * 3600

    if mail_date_utc >= min_valid_date && mail_date_utc <= current_time_utc + future_tolerance
      return mail_date
    end

    sanitized_date = mail_date

    if mail_date_header && mail_date_header.to_s =~ /\b(\d{2})\s+\w+\s+(\d{2,4})\b/
      year_match = mail_date_header.to_s.match(/\b\d{1,2}\s+\w+\s+(\d{2,4})\b/)
      if year_match
        year = year_match[1].to_i
        year = year >= 96 ? 1900 + year : 2000 + year if year < 100
        begin
          sanitized_date = Time.new(year, mail_date.month, mail_date.day, mail_date.hour, mail_date.min, mail_date.sec, mail_date.utc_offset)
        rescue ArgumentError
        end
      end
    end

    if sanitized_date.utc > current_time_utc + future_tolerance || sanitized_date.year < 1996
      sanitized_date = Time.parse("2000-01-01 00:00:00 UTC")
    end

    sanitized_date
  end
end
