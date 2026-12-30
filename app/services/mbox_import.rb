class MboxImport
  def initialize(list, updates, target: nil)
    @list = list
    @updates = updates
    @target = target
    @errors = []
  end

  def run(files)
    files.each do |path|
      raw = +"".b
      position = 1
      File.foreach(path, mode: "rb") do |line|
        if line.match?(/\AFrom [^@]+@[a-z\d-]+(\.[a-z\d-]+)*\.[a-z]+/i)
          unless raw.empty?
            break if process(raw, path, position)
            position += 1
            raw.clear
          end
        else
          raw << line
        end
      end
      process(raw, path, position) unless raw.empty? || @found
      break if @found
    rescue SystemCallError, IOError => e
      @errors << "#{path} read failed (#{e.class})"
    end
    @errors << "Message not found" if @target && !@found
    @errors.each { |error| warn error }
    @errors.empty?
  end

  private

  def process(raw, path, position)
    if @target
      return false unless MessageIdNormalizer.normalize(ListMail::IncomingMail.new(raw).message_id) == @target
      @found = true
    end
    Message.transaction(requires_new: true) do
      message = EmailIngestor.new.ingest_raw(raw, mailing_list: @list, fallback_threading: true, update_existing: @updates)
      raise ArgumentError unless message
    end
    puts "Imported #{path} message #{position}"
    @found
  rescue StandardError, SystemStackError => e
    return false if @target && !@found
    @errors << "#{path} message #{position} failed (#{e.class})"
    @found
  end
end
