require "rails_helper"
require Rails.root.join("db/migrate/20261231120000_nullify_messages_sent_via_identity_on_delete")

RSpec.describe NullifyMessagesSentViaIdentityOnDelete do
  self.use_transactional_tests = false

  let(:conn) { ActiveRecord::Base.connection }

  def run_migration(direction, instance = described_class.new)
    instance.suppress_messages { instance.migrate(direction) }
  end

  def sent_via_fks
    conn.foreign_keys(:messages).select { |fk| fk.column == "sent_via_identity_id" }
  end

  def sent_via_indexes
    conn.select_rows(<<~SQL.squish)
      SELECT c.relname, i.indisvalid
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      WHERE c.relname = 'index_messages_on_sent_via_identity_id'
    SQL
  end

  after do
    fks = sent_via_fks
    if fks.empty?
      conn.add_foreign_key :messages, :identities, column: :sent_via_identity_id, on_delete: :nullify
    elsif fks.any? { |fk| fk.on_delete != :nullify || !fk.validate? } ||
          sent_via_indexes != [ [ "index_messages_on_sent_via_identity_id", true ] ]
      run_migration(:up)
    end
  end

  it "keeps the foreign key intact when add_foreign_key fails and recovers on retry", :aggregate_failures do
    run_migration(:down)
    expect(sent_via_fks.map { |fk| [ fk.on_delete, fk.validate? ] }).to eq([ [ nil, true ] ])

    interrupted = described_class.new
    interrupted.define_singleton_method(:add_foreign_key) { |*, **| raise "simulated interruption" }

    expect { run_migration(:up, interrupted) }.to raise_error("simulated interruption")
    expect(sent_via_fks.map { |fk| [ fk.on_delete, fk.validate? ] }).to eq([ [ nil, true ] ])

    run_migration(:up)
    expect(sent_via_fks.map { |fk| [ fk.on_delete, fk.validate? ] }).to eq([ [ :nullify, true ] ])
    expect(sent_via_indexes).to eq([ [ "index_messages_on_sent_via_identity_id", true ] ])
  end

  it "replaces an invalid concurrent index left by a lock timeout on retry", :aggregate_failures do
    run_migration(:down)

    other = PG.connect(ActiveRecord::Base.lease_connection.raw_connection.conninfo_hash.compact)
    begin
      other.exec("BEGIN; LOCK TABLE messages IN ROW EXCLUSIVE MODE")
      conn.execute("SET lock_timeout = '200ms'")
      expect { run_migration(:up) }.to raise_error(ActiveRecord::LockWaitTimeout)
      expect(sent_via_indexes).to eq([ [ "index_messages_on_sent_via_identity_id", false ] ])
    ensure
      begin
        other.exec("ROLLBACK")
      rescue PG::Error
        nil
      ensure
        other.close unless other.finished?
      end
      conn.execute("SET lock_timeout = 0")
    end

    run_migration(:up)
    expect(sent_via_indexes).to eq([ [ "index_messages_on_sent_via_identity_id", true ] ])
    expect(sent_via_fks.map { |fk| [ fk.on_delete, fk.validate? ] }).to eq([ [ :nullify, true ] ])
  end
end
