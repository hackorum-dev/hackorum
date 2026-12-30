# frozen_string_literal: true

class QuotedEmailFormatter
  HEADER_REGEX = /\AOn .+\b(wrote|said|writes):?\z/i
  INPUT_LIMIT = 1.megabyte
  OUTPUT_LIMIT = 8.megabytes
  Line = Data.define(:depth, :text, :blank)

  class Output
    attr_reader :result

    def initialize(limit)
      @limit = limit
      @result = +""
    end

    def remaining
      @limit - result.bytesize
    end

    def <<(part)
      throw :too_large if part.bytesize > remaining
      result << part
      self
    end
  end

  MESSAGE_ID_PATTERNS = [
    %r{\Ahttps?://(?:www\.)?postgresql\.org/message-id/(?:flat/)?([^?#\s]+)}i,
    %r{\Ahttps?://postgr\.es/m/([^?#\s]+)}i
  ].freeze

  def initialize(body, truncated: false)
    body = body.to_s
    @truncated = truncated || body.bytesize > INPUT_LIMIT
    @body = String.new(body.byteslice(0, INPUT_LIMIT), encoding: Encoding::UTF_8).scrub!("")
  end

  def reference_map
    @reference_map ||= extract_reference_links(lines)
  end

  def to_html
    return plain_text if @truncated

    catch(:too_large) do
      @rendered_refs = {}
      parsed = parse_lines
      return build_html(parsed, find_trailing_quote_start(parsed))
    end
    plain_text
  rescue StandardError => error
    Rails.logger.warn("Message formatting failed (#{error.class})")
    plain_text
  end

  private

  def plain_text
    notice = @truncated ? "<p>Message truncated.</p>" : ""
    "<pre class=\"message-plain\">\n#{ERB::Util.h(@body)}</pre>#{notice}"
  end

  def lines
    @lines ||= @body.gsub("\r\n", "\n").tr("\r", "\n").gsub(/\n{3,}/, "\n\n").split("\n")
  end

  def parse_lines
    lines.map do |line|
      if line =~ /\A\s*(>[>\s]*)(.*)\z/
        markers = Regexp.last_match(1)
        depth = markers.count(">")
        content = Regexp.last_match(2)
        Line.new([ depth, 64 ].min, content, content.strip.empty?)
      else
        Line.new(0, line, line.strip.empty?)
      end
    end
  end

  def find_trailing_quote_start(lines)
    last_nonquote_idx = nil

    lines.each_with_index do |line, idx|
      next if line.blank
      if line.depth.zero? && !quote_header?(line.text)
        last_nonquote_idx = idx
      end
    end

    quote_idx = nil
    lines.each_with_index do |line, idx|
      next unless idx > (last_nonquote_idx || -1)
      if line.depth.positive?
        quote_idx = idx
        break
      end
    end

    return nil unless quote_idx

    has_nonquote_after = lines.each_with_index.any? do |line, idx|
      idx > quote_idx && line.depth.zero? && !line.blank
    end

    return nil if has_nonquote_after

    header_idx = quote_idx - 1
    if header_idx >= 0 && lines[header_idx].depth.zero? && quote_header?(lines[header_idx].text)
      header_idx
    else
      quote_idx
    end
  end

  def quote_header?(text)
    text.strip.match?(HEADER_REGEX)
  end

  def build_html(lines, trailing_start_idx)
    html = Output.new([ 16 * @body.bytesize + 1024, OUTPUT_LIMIT ].min)
    buffer = []
    current_depth = 0
    collapse_started = false

    lines.each_with_index do |line, idx|
      if trailing_start_idx && idx == trailing_start_idx && !collapse_started
        flush_buffer(buffer, html, quoted: current_depth.positive?)
        html << %(<details class="quoted-block">\n)
        html << %(<summary>Show quoted text</summary>\n)
        collapse_started = true
      end

      new_depth = line.depth

      if new_depth != current_depth
        flush_buffer(buffer, html, quoted: current_depth.positive?)
        while current_depth > new_depth
          html << "</blockquote>\n"
          current_depth -= 1
        end
        while current_depth < new_depth
          html << "<blockquote>\n"
          current_depth += 1
        end
      end

      if line.blank
        buffer << :blank
      else
        buffer << line.text
      end
    end

    flush_buffer(buffer, html, quoted: current_depth.positive?)

    while current_depth.positive?
      html << "</blockquote>\n"
      current_depth -= 1
    end

    html << "</details>" if collapse_started
    html.result
  end

  def flush_buffer(buffer, html, quoted: false)
    return if buffer.empty?

    paragraphs = []
    current = []

    buffer.each do |line|
      if line == :blank
        unless current.empty?
          paragraphs << current
          current = []
        end
      else
        current << line
      end
    end

    paragraphs << current unless current.empty?

    paragraphs.each do |para|
      if diff_block?(para)
        html << %(<pre class="message-diff"><code>#{ERB::Util.h(para.join("\n"))}</code></pre>\n)
      else
        html << "<p>"
        para.each_with_index do |line, index|
          html << "<br>" if index.positive?
          linkify_line(html, line, quoted:)
        end
        html << "</p>\n"
      end
    end

    buffer.clear
  end

  def linkify_line(html, line, quoted:)
    if !quoted && (m = line.strip.match(/^\[(\d+)\]\s*[:\-]?\s*(.*)$/))
      num = m[1]
      html << %([#{num}]: <span class="reference-definition" id="ref-#{num}">)
      render_reference(html, num, reference_map[num] || m[2].strip)
      html << "</span>"
    else
      auto_link_html(html, line, references: !quoted)
    end
  end

  def render_reference(html, num, text)
    @rendered_refs[num] ||= begin
      output = Output.new(html.remaining)
      auto_link_html(output, text)
      output.result
    end
    html << @rendered_refs[num]
  end

  URL_RE = %r{https?://[^\s<>"]+}
  URL_TRAILING_RE = /(?<![.,;:!?'])[.,;:!?']+\z/

  def auto_link_html(html, text, references: false)
    pos = 0
    text.scan(URL_RE) do
      match = Regexp.last_match
      url = match[0].sub(URL_TRAILING_RE, "")
      url = url.delete_suffix(")") if url.end_with?(")") && url.count("(") < url.count(")")
      url = url.delete_suffix("]") if url.end_with?("]") && url.count("[") < url.count("]")
      url = url.sub(URL_TRAILING_RE, "")
      start = match.bytebegin(0)
      escaped_segment(html, text.byteslice(pos...start), references)
      append_link(html, url)
      pos = start + url.bytesize
    end
    escaped_segment(html, text.byteslice(pos..), references)
  end

  def escaped_segment(html, raw, references)
    return html << ERB::Util.h(raw) unless references

    pos = 0
    raw.scan(/\[(\d+)\]/) do
      match = Regexp.last_match
      num = match[1]
      next unless (text = reference_map[num])

      html << ERB::Util.h(raw.byteslice(pos...match.bytebegin(0)))
      html << %(<span class="inline-reference" data-controller="hover-popover" )
      html << %(data-action="mouseenter->hover-popover#show mouseleave->hover-popover#scheduleHide">[#{num}])
      html << %(<span class="reference-hover" data-hover-popover-target="popover">)
      render_reference(html, num, text)
      html << "</span></span>"
      pos = match.byteend(0)
    end
    html << ERB::Util.h(raw.byteslice(pos..))
  end

  def append_link(html, url)
    href = if (mid = extract_message_id_from_url(url))
      Rails.application.routes.url_helpers.message_by_id_path(message_id: mid)
    else
      url
    end

    escaped_href = ERB::Util.h(href)
    html << %(<a href=") << escaped_href << %(" target="_blank" rel="noopener">) << escaped_href << "</a>"
  end

  def extract_message_id_from_url(url)
    safe_url = url.gsub("+", "%2B")
    decoded = CGI.unescape(safe_url)
    return unless decoded.valid_encoding?

    MESSAGE_ID_PATTERNS.each do |pattern|
      if (m = decoded.match(pattern))
        mid = CGI.unescape(m[1].gsub("+", "%2B"))
        return mid if mid.valid_encoding?
      end
    end
    nil
  end

  def extract_reference_links(lines)
    refs = {}
    idx = 0
    while idx < lines.length
      line = lines[idx]
      if line.match?(/\A\s*>/)
        idx += 1
        next
      end

      if (m = line.strip.match(/^\[(\d+)\]\s*[:\-]?\s*(.*)$/))
        num = m[1]
        rest = m[2]
        collected = []
        collected << rest.strip unless rest.strip.empty?

        idx += 1
        while idx < lines.length
          nxt = lines[idx]
          break if nxt.match?(/\A\s*>/)
          if nxt.strip.empty?
            idx += 1
            next if collected.empty?
            break
          end
          break if nxt.strip.match?(/^\[\d+\]\s*[:\-]?/)
          collected << nxt.strip
          idx += 1
        end

        refs[num] = collected.join(" ").strip
        next
      end
      idx += 1
    end
    refs
  end

  def diff_block?(lines)
    return false if lines.empty?

    trimmed = lines.map { |l| l.lstrip }
    return true if trimmed.first.start_with?("diff ")
    return true if trimmed.any? { |l| l.start_with?("--- ", "+++ ", "Index:") }

    marker_flags = trimmed.map { |l| l.start_with?("+", "-", "@") }
    marker_count = marker_flags.count(true)
    has_plus = trimmed.any? { |l| l.start_with?("+") }
    has_minus = trimmed.any? { |l| l.start_with?("-") }
    has_hunk = trimmed.any? { |l| l.start_with?("@@") }
    long_marker_lines = trimmed.any? { |l| l.length > 40 && l.start_with?("+", "-") }
    total = trimmed.length

    # Avoid treating pure "-" lists as diffs unless there is "+" or hunk context.
    requires_plus_context = has_plus || has_hunk

    if marker_count == total && total >= 2 && requires_plus_context
      return true if has_hunk || (has_plus && has_minus) || long_marker_lines
    end

    if total >= 3 && marker_count >= 2 && requires_plus_context
      ratio = marker_count.to_f / total
      longest_run = marker_flags.chunk_while { |a, b| a && b }.map(&:length).max || 0
      return true if ratio >= 0.6
      return true if ratio >= 0.5 && longest_run >= 2 && (has_plus || has_minus)
      return true if long_marker_lines && (has_plus || has_minus)
    end

    false
  end
end
