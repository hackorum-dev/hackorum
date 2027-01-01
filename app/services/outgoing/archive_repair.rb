module Outgoing
  class ArchiveRepair
    def initialize(options)
      raise ArgumentError unless (options.keys - %w[archives select close]).empty?
      @sources = options.fetch("archives")
      raise ArgumentError unless @sources.is_a?(Array)

      @selections = decisions(options.fetch("select", {}))
      @closures = decisions(options.fetch("close", {}))
      raise ArgumentError if @selections.keys.intersect?(@closures.keys)
      @selections.each_value do |pair|
        raise ArgumentError unless pair.all? { |n| n.is_a?(Integer) && n.positive? }
      end
      @closures.each_value do |reason, approval|
        raise ArgumentError unless %w[missing irreconcilable].include?(reason) && /\Am\d+\.\d+\z/.match?(approval)
      end
    end

    def preview
      targets = MailRepair.unfinished.order(:id).includes(:sender, :mailing_lists).to_a
      @snapshots = targets.to_h { |message| [ message.id, snapshot(message) ] }
      raise ArgumentError unless ((@selections.keys + @closures.keys) - @snapshots.keys).empty?

      index = targets.group_by { |message| MessageIdNormalizer.normalize(message.message_id) }
      @copies = {}
      @echoes = Hash.new { |hash, id| hash[id] = [] }
      @errors = {}
      hashes = @sources.each_with_index.map do |source, i|
        ArchiveReader.new(source).each do |list, position, raw|
          headers = raw.split(/\r?\n\r?\n/, 2).first
          id = MessageIdNormalizer.normalize(ListMail::IncomingMail.new(headers).message_id)
          next if id.blank?

          index[id]&.each { |message| consider(message, list, raw, [ i + 1, position ]) }
        end
      end
      report(targets)
      return if @errors.any?

      digest([ @sources, hashes, @selections, @closures, @snapshots, @copies.transform_values(&:signature) ])
    rescue ArgumentError, KeyError, SystemCallError, IOError, ActiveRecord::RecordNotFound, SystemStackError
      puts "incomplete"
      nil
    end

    def apply!(token)
      raise ArgumentError unless token.present? && preview == token
      raise ArgumentError unless MailRepair.capture! == @snapshots.keys

      @snapshots.each do |id, before|
        OutgoingAttempt.synchronize do
          rebuild = MailRebuild.lock.find(1)
          work = MailRepair.lock.find(id)
          message = EchoMatch.lock_messages(Message.where(id: id)).sole
          message.attachments.order(:id).lock.load
          message.message_mailing_lists.lock.load
          raise ArgumentError if work.outcome || snapshot(message) != before

          rebuild.update!(completed_at: nil)
          if @closures.key?(id)
            reason, approval = @closures.fetch(id)
            action = "unchanged"
          else
            copy = @copies.fetch(id)
            raise ArgumentError if copy.mismatch(message, selected: @selections.key?(id))
            copy.apply!(message, echoes: @echoes.fetch(id))
            action = "repaired"
          end
          work.update!(outcome: action)
          MailRepairEvent.create!(message_id: id, action: action, reason: reason, approval: approval)
        end
      end
      raise ArgumentError if MailRepair.unfinished.exists?
      puts "repaired=#{@copies.size} unchanged=#{@closures.size}"
    end

    private

    def decisions(input)
      raise ArgumentError unless input.is_a?(Hash)

      input.to_h do |key, value|
        raise ArgumentError unless /\A[1-9]\d*\z/.match?(key) && value.is_a?(Array) && value.size == 2

        [ key.to_i, value ]
      end
    end

    def digest(values) = Digest::SHA256.hexdigest(Marshal.dump(values))

    def snapshot(message)
      event = if MailRepairEvent.connection.data_source_exists?(:mail_repair_events)
        MailRepairEvent.where(message_id: message.id).maximum(:id)
      end
      digest([ event, message.attributes.except("body_tsv"), message.sender.email, message.mailing_list_ids.sort,
        message.attachments.order(:id).map(&:attributes) ])
    end

    def consider(message, list, raw, position)
      id = message.id
      return if @closures.key?(id)
      selected = @selections[id]
      return if selected && selected != position
      return unless message.mailing_list_ids.include?(list.id)

      copy = ArchiveCopy.new(raw, position)
      error = copy.mismatch(message, selected: selected)
      if error
        @errors[id] = error
      elsif @copies.key?(id) && @copies[id].signature != copy.signature
        @errors[id] = :conflict
      else
        @copies[id] = copy
        # Identical cross-posts can come from different lists. Check each copy with its own list.
        @echoes[id] << EchoMatch.new(copy.incoming, copy.parts, list)
      end
    rescue StandardError, SystemStackError
      @errors[id] = :invalid
    end

    def report(targets)
      targets.each do |message|
        id = message.id
        @errors[id] ||= :missing unless @copies[id] || @closures[id]
        reason = @errors[id] || (@closures[id] ? :unchanged : :repair)
        position = @copies[id]&.position
        fields = @copies[id]&.changes(message) unless @errors[id]
        puts [ "id=#{id}", reason, @closures[id]&.first, ("file=#{position.first} record=#{position.last}" if position),
          ("changes=#{fields.join(',')}" if fields) ].compact.join(" ")
      end
      puts "targets=#{targets.size} unresolved=#{@errors.size} unchanged=#{@closures.size}"
    end
  end
end
