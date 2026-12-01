module Triage
  module Processor
    class Client < Lineage::Processor::Client
      FIELD_NAME = /\A[a-z_]{1,40}\z/
      FILE_NAME = %r{\A[A-Za-z0-9_.\/-]{1,100}\z}

      def initialize(server:, token:, prefix: "/api/triage", open_timeout: 10, read_timeout: 600)
        super
      end

      def heartbeat(run_id)
        res = request(Net::HTTP::Post.new(path("/claims/#{run_id}/heartbeat")))
        check!(res, "204", conflict: %w[404 409])
        true
      end

      def submit_result(run_id, fields, result_path: nil, files: {})
        files = files.transform_keys(&:to_s)
        bad = files.keys.reject { |name| name.match?(FILE_NAME) }
        raise ArgumentError, "bad file names: #{bad.map(&:inspect).join(', ')}" if bad.any?

        bad = fields.keys.reject { |k| k.to_s.match?(FIELD_NAME) }
        raise ArgumentError, "bad field names: #{bad.map(&:inspect).join(', ')}" if bad.any?

        boundary = "triage-#{SecureRandom.hex(16)}"
        parts = fields.compact.map { |k, v| field_part(k, clean(v)) }
        parts << result_part(read_file(result_path)) if result_path && File.file?(result_path)
        files.each { |name, file| parts << upload_part(name, file) }
        req = Net::HTTP::Post.new(path("/claims/#{run_id}/result"), "Content-Type" => "multipart/form-data; boundary=#{boundary}")
        req.body = join_parts(boundary, parts)
        res = request(req)
        check!(res, "200", conflict: %w[404 409])
        parse(res)
      end

      def preview_bundle(topic_id, to:)
        raise ArgumentError, "bad topic id #{topic_id.inspect}" unless topic_id.is_a?(Integer) || topic_id.to_s.match?(/\A\d+\z/)

        part = "#{to}.part"
        guard do
          File.open(part, "wb") do |f|
            http.request(authed(Net::HTTP::Get.new(path("/topics/#{topic_id}/bundle")))) do |res|
              check!(res, "200", conflict: %w[404])
              f.truncate(0)
              f.rewind
              res.read_body { |chunk| f.write(chunk) }
            end
          end
        end
        File.rename(part, to)
        to
      rescue
        File.unlink(part) if part && File.exist?(part)
        raise
      end

      private

      def http = super.tap { |h| h.max_retries = 0 }

      def read_file(file)
        File.binread(file)
      rescue SystemCallError, IOError => e
        raise Error, "cannot read #{file}: #{e.message}"
      end

      def clean(value)
        return value.to_s unless value.is_a?(String)

        text = value.encoding == Encoding::BINARY ? value.dup.force_encoding(Encoding::UTF_8) : value.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "")
        text.scrub("").delete("\0")
      end

      def upload_part(name, file)
        bytes = read_file(file)
        "Content-Disposition: form-data; name=\"files[#{name}]\"; filename=\"#{File.basename(name)}\"\r\n" \
          "Content-Type: application/octet-stream\r\n\r\n".b + bytes
      end
    end
  end
end
