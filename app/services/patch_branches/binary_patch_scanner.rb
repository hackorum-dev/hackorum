require "stringio"

module PatchBranches
  # Scans GIT binary patch blocks line by line to bound total binary payload
  # size (literal sizes + delta max(delta_size, target_size)). Delta headers
  # are decoded from base85 and inflated with a hard 64-byte output cap so a
  # delta block cannot expand as a zlib bomb.
  class BinaryPatchScanner
    Error = Class.new(StandardError)
    TimeoutError = Class.new(Error)

    MAX_INFLATED_HEADER = 64
    BASE85_ALPHABET = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~".freeze
    BASE85_DECODE = begin
      table = Array.new(256, -1)
      BASE85_ALPHABET.each_byte.with_index { |b, idx| table[b] = idx }
      table.freeze
    end

    HEADER_RE = /\A(literal|delta) (\d+)\z/

    # Streaming RFC 1950/1951 zlib inflater with a hard output byte cap so even
    # a single LZ77 match symbol never inflates past max_output bytes.
    class BoundedZlibInflate
      DataError = Class.new(StandardError)

      CL_ORDER = [ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 ].freeze
      LEN_BASE = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
      ].freeze
      LEN_EXTRA = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
      ].freeze
      DIST_BASE = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
      ].freeze
      DIST_EXTRA = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
      ].freeze

      def self.build_huffman(lengths)
        bl_count = Array.new(16, 0)
        max_len = 0
        lengths.each do |l|
          next if l.zero?
          bl_count[l] += 1
          max_len = l if l > max_len
        end
        return [ [], 0 ] if max_len.zero?

        left = 1
        (1..max_len).each do |bits|
          left = (left << 1) - bl_count[bits]
          raise DataError, "oversubscribed huffman tree" if left < 0
        end

        next_code = Array.new(16, 0)
        code = 0
        (1..max_len).each do |bits|
          code = (code + bl_count[bits - 1]) << 1
          next_code[bits] = code
        end

        by_len = Array.new(max_len + 1) { {} }
        lengths.each_with_index do |l, sym|
          next if l.zero?
          by_len[l][next_code[l]] = sym
          next_code[l] += 1
        end
        [ by_len, max_len ]
      end

      FIXED_LIT_TABLE = build_huffman(
        Array.new(144, 8) + Array.new(112, 9) + Array.new(24, 7) + Array.new(8, 8)
      ).freeze
      FIXED_DIST_TABLE = build_huffman(Array.new(32, 5)).freeze

      attr_reader :total_out

      def initialize(max_output: MAX_INFLATED_HEADER)
        @max_output = max_output
        @inbuf = +"".b
        @inpos = 0
        @bitbuf = 0
        @bitcount = 0
        @out = +"".b
        @total_out = 0
        @state = :header
        @bfinal = 0
      end

      def finished?
        @state == :done
      end

      def close
        nil
      end

      def inflate(chunk, &stop_if)
        if @state == :done
          @inbuf.clear
          @inpos = 0
          return +"".b
        end

        @inbuf << chunk.b
        start_out = @out.bytesize

        loop do
          break if @state == :done
          break if @total_out >= @max_output
          break if stop_if && stop_if.call(@out)

          case @state
          when :header
            bits = read_bits(16)
            break unless bits
            cmf = bits & 0xff
            flg = (bits >> 8) & 0xff
            unless (cmf & 0x0f) == 8 && (cmf >> 4) <= 7 && (((cmf << 8) | flg) % 31).zero?
              raise DataError, "invalid zlib header"
            end
            raise DataError, "unsupported preset dictionary" unless (flg & 0x20).zero?
            @state = :block_header
          when :block_header
            bits = read_bits(3)
            break unless bits
            @bfinal = bits & 1
            btype = (bits >> 1) & 3
            case btype
            when 0
              align_byte
              @state = :stored_len
            when 1
              @lit_table = FIXED_LIT_TABLE
              @dist_table = FIXED_DIST_TABLE
              @state = :huffman_sym
            when 2
              @state = :dyn_header
            else
              raise DataError, "invalid deflate block type"
            end
          when :stored_len
            bits = read_bits(32)
            break unless bits
            len = bits & 0xffff
            nlen = (bits >> 16) & 0xffff
            raise DataError, "stored block length mismatch" unless (len ^ 0xffff) == nlen
            @stored_rem = len
            @state = len.zero? ? (@bfinal == 1 ? :done : :block_header) : :stored_data
          when :stored_data
            while @stored_rem > 0
              break if @total_out >= @max_output
              break if stop_if && stop_if.call(@out)
              b = read_bits(8)
              break unless b
              @out << b
              @total_out += 1
              @stored_rem -= 1
            end
            break if @stored_rem > 0
            @state = @bfinal == 1 ? :done : :block_header
          when :dyn_header
            bits = read_bits(14)
            break unless bits
            @hlit = (bits & 31) + 257
            @hdist = ((bits >> 5) & 31) + 1
            @hclen = ((bits >> 10) & 15) + 4
            raise DataError, "invalid dynamic block header" if @hlit > 286 || @hdist > 30
            @cl_lengths = Array.new(19, 0)
            @cl_idx = 0
            @state = :dyn_cl_lens
          when :dyn_cl_lens
            while @cl_idx < @hclen
              b = read_bits(3)
              break unless b
              @cl_lengths[CL_ORDER[@cl_idx]] = b
              @cl_idx += 1
            end
            break if @cl_idx < @hclen
            @cl_table = self.class.build_huffman(@cl_lengths)
            @code_lengths = []
            @pending_cl_sym = nil
            @state = :dyn_lens
          when :dyn_lens
            total_codes = @hlit + @hdist
            while @code_lengths.size < total_codes
              sym = @pending_cl_sym || decode_symbol(@cl_table)
              break unless sym
              if sym < 16
                @code_lengths << sym
              else
                @pending_cl_sym = sym
                extra_bits, base_rep = case sym
                when 16 then [ 2, 3 ]
                when 17 then [ 3, 3 ]
                else [ 7, 11 ]
                end
                extra = read_bits(extra_bits)
                break unless extra
                @pending_cl_sym = nil
                repeat = base_rep + extra
                if sym == 16
                  raise DataError, "repeat with no previous length" if @code_lengths.empty?
                  val = @code_lengths.last
                else
                  val = 0
                end
                raise DataError, "dynamic code length overflow" if @code_lengths.size + repeat > total_codes
                repeat.times { @code_lengths << val }
              end
            end
            break if @code_lengths.size < total_codes
            @lit_table = self.class.build_huffman(@code_lengths[0, @hlit])
            @dist_table = self.class.build_huffman(@code_lengths[@hlit, @hdist])
            @state = :huffman_sym
          when :huffman_sym
            sym = decode_symbol(@lit_table)
            break unless sym
            if sym < 256
              @out << sym
              @total_out += 1
            elsif sym == 256
              @state = @bfinal == 1 ? :done : :block_header
            elsif sym <= 285
              @len_idx = sym - 257
              @state = :huffman_len_extra
            else
              raise DataError, "invalid literal/length symbol"
            end
          when :huffman_len_extra
            extra = LEN_EXTRA[@len_idx]
            val = extra.zero? ? 0 : read_bits(extra)
            break unless val
            @copy_len = LEN_BASE[@len_idx] + val
            @state = :huffman_dist
          when :huffman_dist
            sym = decode_symbol(@dist_table)
            break unless sym
            raise DataError, "invalid distance symbol" if sym > 29
            @dist_idx = sym
            @state = :huffman_dist_extra
          when :huffman_dist_extra
            extra = DIST_EXTRA[@dist_idx]
            val = extra.zero? ? 0 : read_bits(extra)
            break unless val
            @copy_dist = DIST_BASE[@dist_idx] + val
            raise DataError, "invalid backreference distance" if @copy_dist > @out.bytesize
            @state = :huffman_copy
          when :huffman_copy
            while @copy_len > 0
              break if @total_out >= @max_output
              break if stop_if && stop_if.call(@out)
              @out << @out.getbyte(@out.bytesize - @copy_dist)
              @total_out += 1
              @copy_len -= 1
            end
            break if @copy_len > 0
            @state = :huffman_sym
          end
        end

        if @state == :done
          @inbuf.clear
          @inpos = 0
        elsif @inpos > 0
          @inbuf = @inpos >= @inbuf.bytesize ? +"".b : @inbuf.byteslice(@inpos..-1)
          @inpos = 0
        end
        @out.byteslice(start_out..-1)
      end

      private

      def ensure_bits(count)
        while @bitcount < count
          return false if @inpos >= @inbuf.bytesize
          @bitbuf |= @inbuf.getbyte(@inpos) << @bitcount
          @inpos += 1
          @bitcount += 8
        end
        true
      end

      def read_bits(count)
        return nil unless ensure_bits(count)
        val = @bitbuf & ((1 << count) - 1)
        @bitbuf >>= count
        @bitcount -= count
        val
      end

      def align_byte
        drop = @bitcount & 7
        return if drop.zero?
        @bitbuf >>= drop
        @bitcount -= drop
      end

      def decode_symbol(table)
        by_len, max_len = table
        raise DataError, "empty huffman table" if max_len.zero?

        code = 0
        (1..max_len).each do |len|
          return nil unless ensure_bits(len)
          code = (code << 1) | ((@bitbuf >> (len - 1)) & 1)
          sym = by_len[len][code]
          if sym
            @bitbuf >>= len
            @bitcount -= len
            return sym
          end
        end
        raise DataError, "invalid huffman code"
      end
    end

    def initialize(limit:, deadline: nil)
      @limit = limit
      @deadline = deadline
      @total = 0
    end

    attr_reader :total

    def scan_file(path)
      File.open(path, "rb") { |io| scan_io(io) }
    end

    def scan_string(content)
      scan_io(StringIO.new(content.b))
    end

    def scan_io(io)
      state = :outside
      delta_size = nil
      delta_inflator = nil
      delta_buf = nil
      delta_done = false
      line_count = 0

      io.each_line do |raw_line|
        line_count += 1
        check_deadline! if (line_count & 255).zero?

        line = raw_line.delete_suffix("\n").delete_suffix("\r")

        case state
        when :outside
          if line == "GIT binary patch"
            state = :expect_header
          end
        when :expect_header
          state, delta_size, delta_inflator, delta_buf, delta_done = parse_block_header(line, required: true)
        when :after_block
          if HEADER_RE.match?(line)
            state, delta_size, delta_inflator, delta_buf, delta_done = parse_block_header(line, required: true)
          elsif line == "GIT binary patch"
            state = :expect_header
          else
            state = :outside
          end
        when :in_literal
          if line.empty?
            state = :after_block
          end
        when :in_delta
          if line.empty?
            finish_delta!(delta_size, delta_inflator, delta_buf, delta_done)
            delta_inflator = nil
            state = :after_block
          elsif !delta_done
            decoded = decode_base85_line(line)
            delta_done = feed_delta(delta_inflator, delta_buf, decoded)
            if delta_done
              close_inflator(delta_inflator)
              delta_inflator = nil
              charge_delta!(delta_size, delta_buf)
            end
          end
        end
      end

      check_deadline!

      case state
      when :expect_header
        raise Error, "invalid GIT binary patch: missing literal or delta size header"
      when :in_delta
        finish_delta!(delta_size, delta_inflator, delta_buf, delta_done)
      end

      @total
    ensure
      close_inflator(delta_inflator)
    end

    private

    def check_deadline!
      return unless @deadline
      return if GitRepo.monotonic_now < @deadline

      raise TimeoutError, "extraction deadline exceeded during binary patch scan"
    end

    def new_delta_inflator
      BoundedZlibInflate.new(max_output: MAX_INFLATED_HEADER)
    end

    def parse_block_header(line, required:)
      match = HEADER_RE.match(line)
      unless match
        raise Error, "invalid GIT binary patch: unparseable block header" if required
        return [ :outside, nil, nil, nil, false ]
      end

      kind = match[1]
      size = match[2].to_i
      if kind == "literal"
        charge!(size)
        [ :in_literal, nil, nil, nil, false ]
      else
        [ :in_delta, size, new_delta_inflator, +"".b, false ]
      end
    end

    def charge!(bytes)
      @total += bytes
      return if @total <= @limit

      raise Error, "binary patch payload size (#{@total} bytes) exceeds limit of #{@limit} bytes"
    end

    def charge_delta!(delta_size, delta_buf)
      target_size = decode_delta_target_size(delta_buf)
      charge!([ delta_size, target_size ].max)
    end

    def finish_delta!(delta_size, inflator, delta_buf, delta_done)
      return if delta_done

      close_inflator(inflator)
      unless two_varints_complete?(delta_buf)
        raise Error, "invalid GIT binary patch: truncated or unparseable delta header"
      end
      charge_delta!(delta_size, delta_buf)
    end

    def decode_base85_line(line)
      raise Error, "invalid GIT binary patch: empty base85 line" if line.empty?

      len_byte = line.getbyte(0)
      expected_bytes =
        if len_byte >= 65 && len_byte <= 90 # 'A'..'Z'
          len_byte - 64
        elsif len_byte >= 97 && len_byte <= 122 # 'a'..'z'
          len_byte - 96 + 26
        else
          raise Error, "invalid GIT binary patch: bad base85 length prefix"
        end

      groups = (expected_bytes + 3) / 4
      unless line.bytesize == 1 + groups * 5
        raise Error, "invalid GIT binary patch: malformed base85 line length"
      end

      out = +"".b
      pos = 1
      groups.times do
        acc = 0
        5.times do
          val = BASE85_DECODE[line.getbyte(pos)]
          raise Error, "invalid GIT binary patch: invalid base85 character" if val < 0
          acc = acc * 85 + val
          pos += 1
        end
        raise Error, "invalid GIT binary patch: base85 overflow" if acc > 0xffffffff
        out << [ acc ].pack("N")
      end
      out.byteslice(0, expected_bytes)
    end

    def feed_delta(inflator, buf, bytes)
      chunk = inflator.inflate(bytes) { |out| two_varints_complete?(out) }
      unless chunk.empty?
        space = MAX_INFLATED_HEADER - buf.bytesize
        buf << chunk.byteslice(0, space) if space > 0
      end
      return true if two_varints_complete?(buf)
      if inflator.finished?
        raise Error, "invalid GIT binary patch: truncated or unparseable delta header"
      end
      if buf.bytesize >= MAX_INFLATED_HEADER || inflator.total_out >= MAX_INFLATED_HEADER
        raise Error, "invalid GIT binary patch: delta header exceeds #{MAX_INFLATED_HEADER} bytes"
      end
      false
    rescue BoundedZlibInflate::DataError => e
      raise Error, "invalid GIT binary patch: delta zlib error (#{e.message})"
    end

    def two_varints_complete?(buf)
      idx = skip_varint(buf, 0)
      return false unless idx
      !skip_varint(buf, idx).nil?
    end

    def skip_varint(buf, offset)
      i = offset
      len = buf.bytesize
      while i < len
        byte = buf.getbyte(i)
        i += 1
        return i if (byte & 0x80).zero?
        return nil if i - offset >= 10
      end
      nil
    end

    def decode_delta_target_size(buf)
      offset = skip_varint(buf, 0)
      raise Error, "invalid GIT binary patch: unparseable delta source size" unless offset

      size = 0
      shift = 0
      i = offset
      while i < buf.bytesize
        byte = buf.getbyte(i)
        size |= (byte & 0x7f) << shift
        i += 1
        return size if (byte & 0x80).zero?
        shift += 7
        raise Error, "invalid GIT binary patch: delta target size varint overflow" if shift > 63
      end
      raise Error, "invalid GIT binary patch: truncated delta target size"
    end

    def close_inflator(inflator)
      inflator&.close
    end
  end
end
