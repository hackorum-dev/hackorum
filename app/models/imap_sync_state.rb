# frozen_string_literal: true

class ImapSyncState < ApplicationRecord
  # what the list mail check counts in log mode
  LIST_MAIL_COUNTS = {
    "refused" => "Would be refused",
    "archived_unmarked" => "List delivery without a mark, already in the archive",
    "marked_not_imported" => "With a mark, not imported because To and Cc name no list",
    "untrusted_author" => "Author not proven by DKIM",
    "junk_marked" => "Junk: list delivery with a mark",
    "junk_unmarked" => "Junk: list delivery without a mark"
  }.freeze

  validates :mailbox_label, presence: true, uniqueness: true

  def self.for_label(label = "INBOX")
    find_or_create_by!(mailbox_label: label) do |s|
      s.last_uid = 0
    end
  end
end
