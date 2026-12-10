module AgenticReviews
  module Colors
    ALL = %w[red orange gray green].freeze
    CATEGORY = %w[red orange gray].freeze
    RANK = { "green" => 0, "gray" => 1, "orange" => 2, "red" => 3 }.freeze

    def self.worst(colors)
      colors.compact.max_by { |c| RANK.fetch(c) }
    end
  end
end
