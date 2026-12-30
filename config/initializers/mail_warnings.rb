# Mail includes the entire malformed header in its warning.
module MailWarnings
  def warn(message, **options)
    return if message.start_with?("WARNING: Ignoring unparsable header ")
    super
  end
end

Warning.singleton_class.prepend(MailWarnings)
