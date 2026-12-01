require "base64"

module Triage
  module Processor
    module LeakCheck
      MIN_SECRET = 20
      CHUNK = 1_048_576
      SPACE = /\A[\x09-\x0d\x20]+|[\x09-\x0d\x20]+\z/n
      DROP_HEAD = [ 0, 2, 3 ].freeze
      DROP_TAIL = [ 0, 2, 1 ].freeze

      def self.hit(paths_by_name, secrets, chunk: CHUNK)
        plain, wrapped = needles(secrets)
        return nil if plain.empty?
        views = [ plain, wrapped ].map { |list| [ list, list.map(&:bytesize).max.to_i - 1 ] }
        paths_by_name.each do |name, path|
          return name if leaks?(path, views, chunk)
        end
        nil
      end

      def self.usable?(secrets) = needles(secrets).first.any?

      def self.needles(secrets)
        usable = Array(secrets).filter_map do |s|
          s = s.to_s.b.gsub(SPACE, "")
          s if s.bytesize >= MIN_SECRET
        end.uniq
        encoded = usable.flat_map { |s| encodings(s) }
        text = usable.flat_map { |s| percent(s) }
        plain = (usable + encoded + text).map(&:b).uniq
        [ plain, encoded.map(&:b).uniq ]
      end

      def self.encodings(secret)
        hex = secret.unpack1("H*")
        list = [ hex, hex.upcase, Base64.strict_encode64(secret).delete("="), Base64.urlsafe_encode64(secret, padding: false) ]
        3.times do |p|
          raw = ("\0" * p).b + secret
          tail = DROP_TAIL[raw.bytesize % 3]
          [ Base64.strict_encode64(raw).delete("="), Base64.urlsafe_encode64(raw, padding: false) ].each do |text|
            needle = text[DROP_HEAD[p]...(text.size - tail)]
            list << needle if needle.size >= MIN_SECRET
          end
        end
        list
      end

      def self.percent(secret)
        [ /[^A-Za-z0-9]/n, /[^A-Za-z0-9\-._~]/n, /[^A-Za-z0-9*\-._]/n ].flat_map do |keep|
          [ "%%%02X", "%%%02x" ].map { |fmt| secret.gsub(keep) { |c| format(fmt, c.ord) } }
        end
      end

      def self.leaks?(path, views, chunk)
        return true unless File.lstat(path).file?
        File.open(path, File::RDONLY | File::NOFOLLOW | File::BINARY) do |f|
          carry = [ "".b, "".b ]
          while (data = f.read(chunk))
            [ data, data.delete("\r\n \t") ].each_with_index do |part, i|
              list, keep = views[i]
              next if list.empty?
              buffer = carry[i] + part
              return true if list.any? { |n| buffer.include?(n) }
              carry[i] = keep.zero? ? "".b : buffer.byteslice([ buffer.bytesize - keep, 0 ].max, keep)
            end
          end
        end
        false
      rescue SystemCallError, IOError
        true
      end

      private_class_method :needles, :encodings, :percent, :leaks?
    end
  end
end
