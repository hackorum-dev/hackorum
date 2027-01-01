# limits for text from users, and from agents that read what strangers write
module AgentText
  ODD = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/
  ODD_IN_TEXT = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}&&[^\n\t]]/

  # -> what is wrong with the value, or nil; line: a name or a title
  def self.problem(value, max, line: false)
    return "is not text" unless value.is_a?(String)
    return "is longer than #{max} characters" if value.length > max

    "has line breaks, control or format characters" if line && value.match?(ODD)
  end
end
