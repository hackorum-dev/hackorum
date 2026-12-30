# frozen_string_literal: true

module ListMailHelper
  LIST_MARK_KEY = "a" * 64

  def list_mark(list: "pgsql-hackers", id: "a@example.com", dkim: "example.com", key: LIST_MARK_KEY, sender: nil)
    sender ||= "#{list}-owner+m12-3456@lists.postgresql.org"
    "v1; from=#{sender}; dkim=#{dkim}; mac=#{ListMail::Mark.sign(key, sender, dkim, id)}"
  end

  # mark: true for a valid one, a String for any other
  def list_mail(list: "pgsql-hackers", id: "a@example.com", mark: nil, dkim: "example.com", return_path: nil,
                from: "Test <test@example.com>", to: "pgsql-hackers@lists.postgresql.org", headers: nil,
                date: "Fri, 2 Jan 2026 12:00:00 +0000", body: "Body")
    mark = list_mark(list: list, id: id, dkim: dkim) if mark == true
    return_path ||= "#{list}-owner+M12-3456@lists.postgresql.org"
    [ "Return-Path: <#{return_path}>", ("X-Hackorum-List-Mark: #{mark}" if mark), headers, "From: #{from}", "To: #{to}",
      "Subject: Hello", "Date: #{date}", ("Message-ID: <#{id}>" if id), "", body, "" ].compact.join("\r\n")
  end

  def list_mail_check(mode = "enforce") = ListMail::Check.new(mode: mode, keys: [ LIST_MARK_KEY ])
end

RSpec.configure { |config| config.include ListMailHelper }
