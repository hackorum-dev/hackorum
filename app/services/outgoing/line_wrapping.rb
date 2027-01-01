module Outgoing
  module LineWrapping
    def self.evidence(text)
      trimmed = text.gsub(/(?<! ) +$/, "").sub(/(?<!\n)\n+\z/, "")
      { "digest" => Digest::SHA256.hexdigest(trimmed), "lengths" => trimmed.split("\n", -1).map(&:length) }
    end

    # LF replaces exactly one space. Original separators must still be present.
    def self.matches?(evidence, delivery)
      lengths = evidence.fetch("lengths")
      line = 0
      column = 0
      restored = +""
      delivery.each_line do |part|
        return false if line >= lengths.size
        width = lengths.fetch(line)
        segment = part.delete_suffix("\n")
        return false if column.positive? && !segment.match?(/\A\P{White_Space}/)
        column += segment.length
        return false if column > width

        restored << segment
        if column == width
          line += 1
          column = 0
          restored << "\n" if part.end_with?("\n")
        else
          return false unless width > 80 && part.end_with?("\n") && segment.match?(/\P{White_Space}\z/)

          restored << " "
          column += 1
        end
      end
      line == lengths.size && Digest::SHA256.hexdigest(restored) == evidence.fetch("digest")
    end
  end
end
