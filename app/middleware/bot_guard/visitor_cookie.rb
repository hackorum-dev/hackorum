class BotGuard
  module VisitorCookie
    NAME = "hk_v".freeze
    FORMAT = /\A(\h{32})\.(\d{1,12})\z/

    def self.read(cookie_jar, now)
      value = cookie_jar.signed[NAME]
      match = FORMAT.match(value) if value.is_a?(String)
      return nil unless match

      first_seen = Time.zone.at(match[2].to_i)
      return nil if first_seen > now

      [ match[1], first_seen ]
    end

    def self.issue(cookie_jar, now)
      id = SecureRandom.hex(16)
      cookie_jar.signed[NAME] = { value: "#{id}.#{now.to_i}", expires: 1.year, httponly: true, same_site: :lax }
      [ id, now ]
    end
  end
end
