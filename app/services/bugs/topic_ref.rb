module Bugs
  module TopicRef
    MAX_ID = 2**63 - 1

    # bare id or any url with /topics/<id>
    def self.id(str)
      str = str.to_s.strip
      id = str[%r{/topics/(\d+)}, 1] || str[/\A\d+\z/]
      id&.to_i&.then { |i| i if i <= MAX_ID }
    end
  end
end
