class BotGuard
  class Slots
    def initialize(settings)
      @settings = settings
      @mutex = Mutex.new
      @nonmember = 0
      @untrusted = 0
      @low = 0
    end

    def acquire(tier, low:)
      acquire_with_reason(tier, low:).first
    end

    # [token, nil] or [nil, name of the full pool]
    def acquire_with_reason(tier, low:)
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
      @mutex.synchronize { { nonmember: @nonmember, untrusted: @untrusted, low: @low } }
    end
  end
end
