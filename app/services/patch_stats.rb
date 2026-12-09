class PatchStats
  def self.count(text)
    added = 0
    removed = 0

    text.to_s.each_line do |line|
      if line.start_with?("+") && !line.start_with?("+++")
        added += 1
      elsif line.start_with?("-") && !line.start_with?("---")
        removed += 1
      elsif line.start_with?("> ")
        added += 1
      elsif line.start_with?("< ")
        removed += 1
      elsif line.start_with?("! ")
        added += 1
        removed += 1
      end
    end

    { added:, removed: }
  end
end
