class BotGuard
  module VisitorCookie
    NAME = "hk_v".freeze
    FORMAT = /\A(\h{32})\.(\d{1,12})(?:\.(\d{1,12}))?\z/

    Visitor = Data.define(:id, :first_seen, :verified_at) do
      def verified?(now, ttl)
        !verified_at.nil? && verified_at <= now && now - verified_at <= ttl
      end
    end

    def self.read(cookie_jar, now)
      value = cookie_jar.signed[NAME]
      match = FORMAT.match(value) if value.is_a?(String)
      return nil unless match

      first_seen = Time.zone.at(match[2].to_i)
      return nil if first_seen > now

      verified_at = Time.zone.at(match[3].to_i) if match[3]
      Visitor.new(id: match[1], first_seen:, verified_at:)
    end

    def self.issue(cookie_jar, now)
      write(cookie_jar, Visitor.new(id: SecureRandom.hex(16), first_seen: now, verified_at: nil))
    end

    def self.write(cookie_jar, visitor)
      value = [ visitor.id, visitor.first_seen.to_i, visitor.verified_at&.to_i ].compact.join(".")
      cookie_jar.signed[NAME] = { value:, expires: 1.year, httponly: true, same_site: :lax }
      visitor
    end
  end
end
