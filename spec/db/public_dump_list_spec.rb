require "rails_helper"

RSpec.describe "db/public_dump/list.txt" do
  let(:connection) { ActiveRecord::Base.connection }
  let(:private_tables) { PublicDumpList.private_tables }
  let(:columns) { PublicDumpList.columns }
  let(:public_tables) { columns.map(&:table).uniq }
  let(:real_columns) do
    public_tables.select { |t| connection.table_exists?(t) }
                 .flat_map { |t| connection.columns(t).reject(&:virtual?).map { |c| [ "#{t}.#{c.name}", c ] } }.to_h
  end

  it "has every table once" do
    listed = private_tables + public_tables
    expect(listed.tally.select { |_, n| n > 1 }).to be_empty
    expect(connection.tables - listed).to be_empty,
      "new tables: #{(connection.tables - listed).join(', ')}. Add them to db/public_dump/list.txt, as private unless every visitor can see the data"
    expect(listed - connection.tables).to be_empty, "tables that do not exist: #{(listed - connection.tables).join(', ')}"
  end

  it "has every column of the public tables once" do
    listed = columns.map { |c| "#{c.table}.#{c.name}" }
    expect(listed.tally.select { |_, n| n > 1 }).to be_empty
    expect(real_columns.keys - listed).to be_empty,
      "new columns: #{(real_columns.keys - listed).join(', ')}. Add them to db/public_dump/list.txt, as private unless every visitor can see the data"
    expect(listed - real_columns.keys).to be_empty, "columns that do not exist: #{(listed - real_columns.keys).join(', ')}"
  end

  it "has no public column that refers to a private table" do
    refs = public_tables.flat_map { |t| connection.foreign_keys(t) }
                        .select { |fk| private_tables.include?(fk.to_table) }.map { |fk| "#{fk.from_table}.#{fk.column}" }
    expect(refs).to include("aliases.user_id")
    expect(refs & columns.reject(&:private?).map { |c| "#{c.table}.#{c.name}" }).to be_empty
  end

  it "has private columns that can be left out or have a replacement" do
    stuck = columns.select { |c| c.private? && c.sql.nil? }.reject do |c|
      column = real_columns["#{c.table}.#{c.name}"]
      column.null || column.default || column.default_function
    end
    expect(stuck.map { |c| "#{c.table}.#{c.name}" }).to be_empty
  end
end
