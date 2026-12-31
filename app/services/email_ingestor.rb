# frozen_string_literal: true

class EmailIngestor
  # trusted_author: false for a From address that nothing proves. The mail then changes nothing for its owner.
  def ingest_raw(raw_message, mailing_list:, fallback_threading: false, trust_date: false, update_existing: [],
                 trusted_author: true)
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

    body = normalize_body(extract_body(m))
    reply_to_message_id = m.in_reply_to ? clean_reference(m.in_reply_to) : nil

    existing_message = Message.find_by_message_id(message_id)
    if existing_message
      update_existing_message(existing_message, body: body, sent_at: sent_at,
                              reply_to_message_id: reply_to_message_id, update_existing: update_existing)
      associate_mailing_list(existing_message, mailing_list)
      return existing_message
    end

    pending_echo = trusted_author && find_pending_echo(
      reply_to_message_id: reply_to_message_id,
      from_addresses: extract_from_emails(m),
      echo_body: body,
      echo_sent_at: sent_at,
      echo_file_names: @parts.files.map(&:name)
    )
    if pending_echo
      pending_echo.update_columns(message_id: message_id) if pending_echo.message_id != message_id
      update_existing_message(pending_echo, body: body, sent_at: sent_at,
                              reply_to_message_id: reply_to_message_id, update_existing: update_existing)
      associate_mailing_list(pending_echo, mailing_list)
      return pending_echo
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
      existing_message = Message.find_by(message_id: message_id)
      raise unless existing_message
      associate_mailing_list(existing_message, mailing_list)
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

    msg
  end

  private

  def associate_mailing_list(message, mailing_list)
    MessageMailingList.find_or_create_by!(message: message, mailing_list: mailing_list)
  end

  def update_existing_message(message, body:, sent_at:, reply_to_message_id:, update_existing:)
    return if update_existing.empty? && message.state != Message::STATE_PENDING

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

    # Echo of an outgoing pending message has arrived from the list.
    # Counters fired at draft-send time, so just flip the state.
    flipped_to_sent = false
    if message.state == Message::STATE_PENDING
      updates[:state]   = Message::STATE_SENT
      updates[:sent_at] = message.sent_at
      flipped_to_sent = true
    end

    message.update_columns(updates) if updates.any?
    message.recompute_patch_paths! if updates.key?(:body)
    resync_activity_after_date_change(message) if date_changed
    FeedEvents::Recorder.message_redated(message) if date_changed

    if flipped_to_sent
      pending_age = message.sent_at ? (Time.current - message.sent_at).to_i : nil
      ActiveSupport::Notifications.instrument("outgoing.echo.matched",
        message_id: message.message_id,
        pending_age_seconds: pending_age)
    end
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

  def resolve_threading(m, reply_to_message_id, import_log)
    reply_to_msg = nil

    if reply_to_message_id
      reply_to_msg = Message.find_by_message_id(reply_to_message_id)
      import_log += "Reply to msg id not found: #{reply_to_message_id}" unless reply_to_msg
    end

    if m.references && reply_to_msg.nil?
      references = m.references
      references = [] unless references
      references = [ references ] if references.is_a?(String)
      # nearest ancestor first
      references.reverse_each do |ref|
        reply_to_msg = Message.find_by_message_id(clean_reference(ref))
        break if reply_to_msg
        import_log += "Reference msg id not found: #{clean_reference(ref)}" unless reply_to_msg
      end
    end

    [ reply_to_msg, import_log ]
  end

  def extract_body(m)
    body = nil
    if m.parts.size.positive?
      body = body_text(m.parts) || body_text(m.parts, include_files: true)
    else
      body = @parts.decode(m)
    end
    normalized = body.to_s.dup
    return MailParts.text(normalized) if normalized.encoding == Encoding::BINARY
    normalized.encode!("UTF-8", invalid: :replace, undef: :replace, replace: "?")
    normalized
  end

  def normalize_body(body)
    text = body.to_s.dup
    text.delete!("\000")
    text.gsub!("\r\n", "\n")
    text.gsub!("\r", "\n")
    text
  end

  def body_text(parts, include_files: false)
    %i[plain html broken].each do |kind|
      text = part_text(parts, kind, include_files)
      return text if text
    end
    nil
  end

  def part_text(parts, kind, include_files)
    parts.each do |part|
      next if !include_files && @parts.file?(part)

      text = if part.parts.any?
        part_text(part.parts, kind, include_files)
      elsif kind == :plain && part.mime_type == "text/plain"
        @parts.decode(part)
      elsif kind == :html && part.mime_type == "text/html"
        Nokogiri::HTML(@parts.decode(part)).text.strip
      elsif kind == :broken && part.multipart?
        @parts.decode(part)
      end
      return text if text.present?
    end
    nil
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

  # Gmail rewrites Message-IDs on send, so the echo from the list has a different
  # id than the pending row we created. Match heuristically on parent reference,
  # sender, body fragment, and time window.
  PENDING_ECHO_WINDOW = 24.hours
  PENDING_ECHO_MIN_BODY = 20

  def find_pending_echo(reply_to_message_id:, from_addresses:, echo_body:, echo_sent_at:, echo_file_names: [])
    return nil if from_addresses.empty?

    scope = Message.pending
    scope = scope.where(reply_to_message_id: reply_to_message_id) if reply_to_message_id.present?

    reference_time = echo_sent_at || Time.current
    scope = scope.where(sent_at: (reference_time - PENDING_ECHO_WINDOW)..(reference_time + PENDING_ECHO_WINDOW))

    sender_alias_ids = Alias.where("LOWER(email) IN (?)", from_addresses).pluck(:id)
    return nil if sender_alias_ids.empty?
    scope = scope.where(sender_id: sender_alias_ids)

    candidates = scope.to_a
    return nil if candidates.empty?

    echo_normalized = normalize_for_body_match(echo_body)
    echo_names = echo_file_names.compact.sort
    pending_names = Attachment.where(message_id: candidates.map(&:id)).pluck(:message_id, :file_name)
                              .group_by(&:first).transform_values { |rows| rows.map(&:last).compact.sort }

    matches = candidates.select do |c|
      pending_normalized = normalize_for_body_match(c.body)
      if pending_normalized.length >= PENDING_ECHO_MIN_BODY
        echo_normalized.include?(pending_normalized)
      elsif pending_names.key?(c.id)
        echo_names.any? && pending_names[c.id] == echo_names &&
          (pending_normalized.empty? || echo_normalized.include?(pending_normalized))
      else
        false
      end
    end

    matches.size == 1 ? matches.first : nil
  end

  def normalize_for_body_match(text)
    text.to_s.gsub(/\s+/, " ").strip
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
