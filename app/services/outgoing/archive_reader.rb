module Outgoing
  class ArchiveReader
    ENVELOPE = /\AFrom \S+@\S+ (?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) +\d{1,2} \d{2}:\d{2}:\d{2} (?:\S+ )?\d{4}(?: \S+)?\r?\n\z/

    def initialize(source)
      @list = MailingList.find_by!(identifier: source.fetch("list"))
      @path = source.fetch("path")
      @framing = source.fetch("framing")
      raise ArgumentError unless %w[postgresql unpadded].include?(@framing)
    end

    def each
      digest = Digest::SHA256.new
      position = 0
      record = nil
      File.foreach(@path, mode: "rb") do |line|
        digest.update(line)
        if line.match?(ENVELOPE)
          yield @list, position, unframe(record) if record
          position += 1
          record = +"".b
        else
          raise ArgumentError unless record
          record << line
        end
      end
      raise ArgumentError unless record
      yield @list, position, unframe(record)
      digest.hexdigest
    end

    private

    def unframe(raw)
      if @framing == "postgresql"
        raise ArgumentError unless raw.match?(/\n\r?\n\z/)
        raw.sub!(/\r?\n\z/, "")
      end
      raise ArgumentError unless raw.match?(/\r?\n\r?\n/)

      raw
    end
  end
end
