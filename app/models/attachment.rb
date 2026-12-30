class Attachment < ApplicationRecord
  belongs_to :message

  PATCH_SUBMISSION_BASE_EXTS    = %w[patch diff diffs].freeze
  PATCH_SUBMISSION_WRAPPER_EXTS = [ "", ".gz", ".bz2", ".txt" ].freeze
  PATCH_SUBMISSION_EXTENSIONS   = PATCH_SUBMISSION_BASE_EXTS.flat_map { |b|
    PATCH_SUBMISSION_WRAPPER_EXTS.map { |w| ".#{b}#{w}" }
  }.freeze
  PATCH_SUBMISSION_EXCLUDE_PATTERNS = %w[nocfbot no_cfbot].freeze
  PATCH_SUBMISSION_EXCLUDE_REGEX = Regexp.union(PATCH_SUBMISSION_EXCLUDE_PATTERNS).freeze
  PATCH_SUBMISSION_CONTENT_TYPES = %w[text/x-diff text/x-patch application/x-patch].freeze
  # Matches the historical pg-hackers naming conventions the extension list misses:
  # bare basenames like /bjm/diff, /rtmp/diff, "patch"; numeric suffix like foo.patch.3.
  PATCH_SUBMISSION_FILENAME_REGEX = %r{
    (?:\A|/)(?:patch|diff)\z
    |
    \.(?:patch|diff|diffs)(?:\.\d+)?\z
  }ix.freeze

  METADATA_COLUMNS = %w[id message_id file_name content_type byte_size created_at updated_at].freeze

  # everything but the body
  scope :metadata, -> { select(*METADATA_COLUMNS.map { |name| arel_table[name] }) }

  PREVIEW_LIMIT = 2.megabytes
  MESSAGE_LIMIT = 8.megabytes

  scope :for_preview, ->(individual: false) {
    size = "COALESCE(octet_length(attachments.body), 0)"
    allowed = "#{size} <= #{PREVIEW_LIMIT}"
    unless individual
      total = "SUM(#{size}) FILTER (WHERE #{allowed}) OVER (PARTITION BY attachments.message_id)"
      allowed = "#{allowed} AND #{total} <= #{MESSAGE_LIMIT}"
    end
    metadata.select("NOT (#{allowed}) AS preview_excluded", "CASE WHEN #{allowed} THEN attachments.body END AS body")
            .order(:id).readonly
  }

  def preview_excluded?
    self[:preview_excluded]
  end

  before_save :store_byte_size, if: -> { has_attribute?(:body) && (new_record? || will_save_change_to_body?) }
  after_create :mark_topic_has_attachments
  after_destroy :update_topic_has_attachments
  attr_accessor :defer_patch_index
  after_save :recompute_message_patch_submission, unless: :defer_patch_index
  after_destroy :recompute_message_patch_submission

  # This list is in no way comprehensive. It can be extended as needed.
  TEXT_APPLICATION_TYPES = %w[
    application/json
    application/sql
    application/x-perl
    application/x-python
    application/x-ruby
    application/x-sh
    application/x-shellscript
    application/xml
    application/yaml
  ].freeze

  def text?
    return true if content_type&.start_with?("text/")
    return true if content_type&.end_with?("+xml", "+json")
    TEXT_APPLICATION_TYPES.include?(content_type)
  end

  def patch?
    patch_extension? || patch_content?
  end

  def patch_extension?
    file_name&.ends_with?(".patch", ".diff")
  end

  # nocfbot first: only a nocfbot file makes the lineage test read the body
  def patch_submission_candidate?
    !nocfbot? && lineage_patch_candidate?
  end

  def nocfbot?
    return false if file_name.blank?
    name_lower = file_name.downcase
    PATCH_SUBMISSION_EXCLUDE_PATTERNS.any? { |p| name_lower.include?(p) }
  end

  def lineage_patch_candidate?
    return false if file_name.blank?
    return true if nocfbot? && patch_content?
    name_lower = file_name.downcase.sub(/[._-]*#{PATCH_SUBMISSION_EXCLUDE_REGEX}\z/, "")
    return true if PATCH_SUBMISSION_EXTENSIONS.any? { |ext| name_lower.end_with?(ext) }
    return true if name_lower.match?(PATCH_SUBMISSION_FILENAME_REGEX)
    PATCH_SUBMISSION_CONTENT_TYPES.any? { |ct| content_type&.downcase&.start_with?(ct) }
  end

  def decoded_body
    Base64.decode64(body) if body.present?
  end

  def decoded_body_utf8
    raw = decoded_body
    return unless raw

    utf8 = raw.dup
    utf8.force_encoding("UTF-8")
    return utf8 if utf8.valid_encoding?

    raw.encode("UTF-8", invalid: :replace, undef: :replace, replace: "\uFFFD")
  end

  def diff_line_stats
    return { added: 0, removed: 0 } unless patch?
    return @diff_line_stats if defined?(@diff_line_stats)

    text = decoded_body_utf8
    return @diff_line_stats = { added: 0, removed: 0 } unless text.present?

    @diff_line_stats = PatchStats.count(text)
  end

  private

  def store_byte_size
    self.byte_size = body.nil? ? 0 : Base64.decode64(body).bytesize
  end

  def patch_content?
    raw = decoded_body
    raw && (raw.start_with?("diff ", "--- ", "*** ", "Index:") ||
      raw.include?("@@") || raw.include?("***************"))
  end

  def mark_topic_has_attachments
    topic = message&.topic
    return unless topic

    topic.update_column(:has_attachments, true) unless topic.has_attachments?
  end

  def recompute_message_patch_submission
    message&.recompute_patch_submission!
    message&.recompute_patch_paths!
  end

  def update_topic_has_attachments
    topic = message&.topic
    return unless topic

    has_any = topic.attachments.exists?
    topic.update_column(:has_attachments, has_any) if topic.has_attachments? != has_any
  end
end
