# db/public_dump/list.txt as the specs need it
module PublicDumpList
  PATH = Rails.root.join("db/public_dump/list.txt")
  Column = Struct.new(:table, :name, :private?, :sql)

  module_function

  def private_tables
    PATH.read.scan(/^private (\w+)$/).flatten
  end

  def columns
    table = nil
    PATH.each_line(chomp: true).filter_map do |line|
      table = $1 if line =~ /^table (\w+)$/
      next if line.start_with?("  rows:")

      Column.new(table, $1, $2.present?, $3) if line =~ /^  (\w+)( private)?(?:: (.+))?$/
    end
  end
end
