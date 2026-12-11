class BotGuard
  class Slots
    def initialize(settings)
      @settings = settings
      @mutex = Mutex.new
      @nonmember = 0
      @untrusted = 0
      @low = 0
      @visitors = Hash.new(0)
    end

    def acquire(tier, low:, visitor: nil)
      acquire_with_reason(tier, low:, visitor:).first
    end

    # [token, nil] or [nil, name of the full pool]
    def acquire_with_reason(tier, low:, visitor: nil)
      return [ :member, nil ] if tier == :member

      @mutex.synchronize do
        return [ nil, "nonmember_cap" ] if @nonmember >= @settings.nonmember_cap

        if tier == :untrusted
          return [ nil, "untrusted_cap" ] if @untrusted >= @settings.untrusted_cap
          return [ nil, "low_cap" ] if low && @low >= @settings.low_cap

          @untrusted += 1
          @low += 1 if low
          @nonmember += 1
          [ low ? :low : :untrusted, nil ]
        elsif visitor
          if @visitors[visitor] >= @settings.visitor_cap && @nonmember >= @settings.nonmember_cap - 1
            return [ nil, "visitor_cap" ]
          end

          @visitors[visitor] += 1
          @nonmember += 1
          [ [ :regular, visitor ], nil ]
        else
          @nonmember += 1
          [ :regular, nil ]
        end
      end
    end

    def release(token)
      @mutex.synchronize do
        case token
        when :regular
          @nonmember -= 1
        when Array
          @nonmember -= 1
          visitor = token.last
          @visitors.delete(visitor) if (@visitors[visitor] -= 1) <= 0
        when :untrusted
          @nonmember -= 1
          @untrusted -= 1
        when :low
          @nonmember -= 1
          @untrusted -= 1
          @low -= 1
        end
      end
    end

    def counts
      @mutex.synchronize { { nonmember: @nonmember, untrusted: @untrusted, low: @low, visitors: @visitors.size } }
    end
  end
end
