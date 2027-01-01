require "rails_helper"
require "open3"
require "zlib"

# Runs the real script on databases of its own and imports what it writes.
RSpec.describe "db/public_dump/dump.sh" do
  raw = ActiveRecord::Base.connection.raw_connection
  tool = `pg_dump --version 2>/dev/null`[/\d+/].to_i
  usable = tool == raw.server_version / 10_000
  raise "needs pg_dump of the version of the server" if ENV["CI"] && !usable

  before(:all) do
    skip "needs pg_dump of the version of the server" unless usable

    connection = ActiveRecord::Base.connection.raw_connection
    @env = { "PGHOST" => connection.host, "PGPORT" => connection.port.to_s, "PGUSER" => connection.user,
             "PGPASSWORD" => connection.pass.presence, "PGOPTIONS" => "-c client_min_messages=warning" }.compact
    @test_db = connection.db
    @dir = Pathname(Dir.mktmpdir("public_dump"))
    @schema = sh("pg_dump", "--schema-only", "--no-owner", "--no-privileges", @test_db)
    create_db(source)
    psql(source, @schema)
    @db = PG.connect(host: connection.host, port: connection.port, user: connection.user, password: connection.pass, dbname: source)
    @db.exec("SET client_min_messages = warning; SET session_replication_role = replica")
    seed
    @out, status = dump
    raise @out unless status.success?

    @schema_sql = read("public/schema-2026-12.sql.gz")
    @public_sql = read("public/public-data-2026-12.sql.gz")
    [ public_only, full ].each do |name|
      create_db(name)
      psql(name, @schema_sql)
      import(name, @public_sql)
    end
    import(full, read("private/private-data-2026-12.sql.gz"))
  end

  after(:all) do
    @db&.close
    [ source, public_only, full ].each { |name| drop_db(name) } if @env
    FileUtils.rm_rf(@dir) if @dir
  end

  def source = "#{@test_db}_dump_source"
  def public_only = "#{@test_db}_dump_public"
  def full = "#{@test_db}_dump_full"

  def sh(*cmd, stdin: "")
    out, err, status = Open3.capture3(@env, *cmd, stdin_data: stdin)
    raise "#{cmd.first}: #{err}" unless status.success?

    out
  end

  def psql(name, sql) = sh("psql", "-X", "-v", "ON_ERROR_STOP=1", "-Atq", "-d", name, stdin: sql)
  def import(name, sql) = psql(name, "SET session_replication_role = replica;\n#{sql}")
  def drop_db(name) = psql("postgres", "DROP DATABASE IF EXISTS \"#{name}\"")
  def rows(name, sql) = psql(name, sql).lines(chomp: true)
  def read(file) = Zlib::GzipReader.open(@dir.join(file), external_encoding: "UTF-8", &:read)
  def files = Dir.glob("{public,private}/**/*", File::FNM_DOTMATCH, base: @dir).select { |f| @dir.join(f).file? }.sort - [ "private/.lock" ]
  def state = files.to_h { |f| [ f, Digest::MD5.file(@dir.join(f)).hexdigest ] }

  def create_db(name)
    drop_db(name)
    psql("postgres", "CREATE DATABASE \"#{name}\" TEMPLATE template0")
  end

  def dump(list: PublicDumpList::PATH.read, month: "2026-12", env: {})
    Open3.capture2e(@env.merge("PGDATABASE" => source, "DUMP_ROOT" => @dir.to_s, "STAMP" => month).merge(env),
                    "bash", Rails.root.join("db/public_dump/dump.sh").to_s, stdin_data: list)
  end

  # a directory for PATH with one command that fails, or runs something else first, when its arguments match
  def broken(command, pattern, first: "exit 1")
    bin = @dir.join("bin-#{command}").tap(&:mkpath)
    real = sh("bash", "-c", "command -v #{command}").strip
    bin.join(command).write(%(#!/bin/bash\nif [[ "$*" == #{pattern} ]]; then #{first}; fi\nexec #{real} "$@"\n))
    bin.join(command).chmod(0o755)
    { "PATH" => "#{bin}:#{ENV.fetch('PATH')}" }
  end

  HIDDEN = /hidden|777777|2007-07-07/

  def filler(type, hidden)
    case type
    when /\[\]\z/ then hidden && type.start_with?("character", "text", "timestamp") ? "{#{filler(type.delete_suffix('[]'), true)}}" : "{}"
    when "bigint", "integer", "smallint", "double precision", /\Anumeric/ then hidden ? (type == "smallint" ? 7777 : 777_777) : 1
    when "boolean" then hidden
    when "jsonb" then hidden ? '{"hidden": 1}' : "{}"
    when "date" then hidden ? "2007-07-07" : "2020-01-01"
    when /\Atimestamp/ then hidden ? "2007-07-07 07:07:07" : "2020-01-01 00:00:00"
    when /\A(character|text|bytea)/ then hidden ? "hidden" : "x"
    when "uuid" then SecureRandom.uuid
    else @db.exec("SELECT enumlabel FROM pg_enum WHERE enumtypid = '#{type}'::regtype ORDER BY enumsortorder LIMIT 1").getvalue(0, 0)
    end
  end

  # fills what has to be there, and all private columns with values that must not get out
  def add(table, attrs = {})
    @private ||= PublicDumpList.private_tables.to_set
    @hidden ||= PublicDumpList.columns.select(&:private?).to_set { |c| [ c.table, c.name ] }
    @columns ||= Hash.new do |h, t|
      h[t] = @db.exec_params(<<~SQL, [ t.to_s ]).to_a
        SELECT attname, format_type(atttypid, atttypmod) AS type, attnotnull = 't' AND NOT atthasdef AS needed
        FROM pg_attribute WHERE attrelid = $1::regclass AND attnum > 0 AND NOT attisdropped AND attgenerated = ''
      SQL
    end
    values = @columns[table].filter_map do |c|
      name = c["attname"]
      next [ name, attrs[name.to_sym] ] if attrs.key?(name.to_sym)

      hidden = @private.include?(table.to_s) || @hidden.include?([ table.to_s, name ])
      [ name, filler(c["type"], hidden) ] if hidden || c["needed"] == "t"
    end.to_h
    values.transform_values! { |v| v.is_a?(Hash) || v.is_a?(Array) ? v.to_json : v }
    @db.exec_params("INSERT INTO #{table} (#{values.keys.map { |k| %("#{k}") }.join(', ')})
                     VALUES (#{values.keys.each_index.map { |i| "$#{i + 1}" }.join(', ')})", values.values)
  end

  def sequences
    @sequences ||= @db.exec(<<~SQL).values
      SELECT pg_get_serial_sequence(c.oid::regclass::text, attname), c.oid::regclass, attname
      FROM pg_class c JOIN pg_attribute ON attrelid = c.oid AND attnum > 0 AND NOT attisdropped
      WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace AND pg_get_serial_sequence(c.oid::regclass::text, attname) IS NOT NULL
    SQL
  end

  def seed
    # the filled rows make no sense to the checks
    @db.exec("SELECT format('ALTER TABLE %s DROP CONSTRAINT %I', conrelid::regclass, conname) AS sql FROM pg_constraint
              WHERE contype = 'c' AND connamespace = 'public'::regnamespace").each { |row| @db.exec(row["sql"]) }
    PublicDumpList.private_tables.each { |t| add(t) }
    add(:mail_rebuilds, id: 1)
    %w[confirmed repaired unchanged].each_with_index { |v, i| add(:mail_repairs, message_id: i + 1, outcome: v) }
    @db.exec("CREATE TABLE later_table (id bigserial PRIMARY KEY, note text); INSERT INTO later_table (note) VALUES ('hidden')")

    # 1 sends, 2 only gets mail, 3 has only an account, 4 starts a thread, 5 is only a contributor
    { 1 => 12, 2 => 20, 3 => 30, 4 => 40, 5 => nil }.each { |id, default| add(:people, id: id, default_alias_id: default, created_at: "2007-07-07") }
    { 10 => 1, 11 => 1, 12 => 1, 20 => 2, 30 => 3, 40 => 4 }.each do |id, person|
      seen = [ 10, 11, 20, 40 ].include?(id)
      add(:aliases, id: id, person_id: person, name: seen ? "Name #{id}" : "hidden", email: "#{seen ? 'a' : 'hidden'}#{id}@example.com",
                    sender_count: id == 11 ? 2 : 0, updated_at: "2007-07-07")
    end
    add(:contributor_memberships, person_id: 5)
    add(:people, id: 7, created_at: "2007-07-07")

    [ 1, 2 ].each { |id| add(:topics, id: id, title: "Topic #{id}", creator_id: 40, creator_person_id: 4) }
    add(:messages, id: 1, topic_id: 1, sender_id: 10, sender_person_id: 1, body: "tab\t back\\slash\nline \\. äö")
    add(:messages, id: 2, topic_id: 2, sender_id: 11, sender_person_id: 1, body: "delivered\n", created_at: "2025-03-01 01:02:03")
    add(:attachments, id: 1, message_id: 2, file_name: "a.patch", content_type: "text/plain; charset=utf-8",
        body: Base64.encode64("abc\n"), byte_size: 4)
    # too many words for the search index, which has only the start of it
    add(:messages, id: 3, topic_id: 2, sender_id: 11, sender_person_id: 1, body: (1..110_000).map { |i| "word#{i}" }.join(" "), body_search_length: 1000)
    add(:mentions, id: 1, message_id: 1, alias_id: 20, person_id: 2)

    [ [ 1, "done", false ], [ 2, "done", true ], [ 3, "failed", false ] ].each do |id, status, differs|
      add(:classification_runs, id: id, topic_id: id, status: status, kind: differs ? "feature" : "hidden", size: differs ? "large" : "hidden",
                                not_a_bug: true, enhancement: true, finished_at: "2024-01-0#{id}", created_at: "2007-07-07", updated_at: "2007-07-07")
      add(:classification_states, id: id, topic_id: id, classification_run_id: id, kind: "bug", llm_differs: differs)
    end
    add(:classification_runs, id: 4, topic_id: 1, status: "claimed", created_at: "2007-07-07")

    add(:patchset_runs, id: 1, topic_id: 1, status: "done", story: "hidden", created_at: "2023-01-01", finished_at: "2024-05-01")
    add(:patchset_runs, id: 2, topic_id: 1, status: "done", story: "The story", model: "m", created_at: "2023-01-02", finished_at: "2024-01-01")
    add(:patchset_runs, id: 3, topic_id: 1, status: "claimed", created_at: "2007-07-07")
    [ 1, 2 ].each { |id| add(:patchset_lineages, id: id, patchset_run_id: id, reason: id == 1 ? "hidden" : "why") }

    (1..5).each { |id| add(:commits, id: id, sha: "sha#{id}") }
    add(:commit_topics, commit_id: 1, topic_id: 1)
    reviews = [
      { reviewer: "Rev One", source: "trailer", coverage: "final", note: "looked", confidence: 1, reviewed_message_ids: [ 777_777 ], reviewer_message_id: 777_777 },
      { reviewer: "Rev Two", source: "llm", coverage: "earlier", note: "suggested" }
    ]
    unlinked = [
      { reviewer: "hidden", source: "trailer", coverage: "final", note: "hidden", confidence: 0.5 },
      { reviewer: "hidden", coverage: "none", note: "not assessed" },
      { reviewer: "hidden", source: "llm", coverage: "earlier", note: "hidden" }
    ]
    verdict = { topic_id: 1, patchset_run_id: 2, verdict: "as_is" }
    add(:commit_verdicts, verdict.merge(id: 1, commit_id: 1, evidence: "seen", reviews: reviews))
    add(:commit_verdicts, verdict.merge(id: 2, commit_id: 2, evidence: "hidden", reviews: unlinked))
    add(:commit_verdicts, verdict.merge(id: 3, commit_id: 3, verdict: "undecided", origin: "trailer"))
    add(:commit_verdicts, verdict.merge(id: 4, commit_id: 4, verdict: "undecided", origin: "overlap", evidence: "hidden"))
    add(:commit_verdicts, verdict.merge(id: 5, commit_id: 5, verdict: "not_this_thread", evidence: "hidden"))
    add(:commit_verdicts, verdict.merge(id: 6, commit_id: 1, patchset_run_id: 1, evidence: "hidden"))

    [ [ "parsed", 1, "Ann", "ann@example.com" ], [ "llm", 1, "hidden", "hidden@example.com" ],
      [ "llm", nil, "Bea", "hidden@example.com" ], [ "llm", nil, "hidden@example.com", nil ] ].each.with_index(1) do |(source, person, name, email), id|
      add(:commit_people, id: id, commit_id: 1, source: source, person_id: person, raw_name: name, raw_email: email)
    end

    add(:patch_branches, id: 1, topic_id: 1, message_id: 1, branch_name: "b1", superseded_by_id: 2, latest_ci_run_id: 1,
                         failure_reason: "#{'f' * 2000}hidden")
    add(:patch_branches, id: 2, topic_id: 1, message_id: 2, branch_name: "hidden", lineage_only: true, latest_ci_run_id: 2)
    payload = { build: { ok: true, log: "hidden" }, ccache: { hit: 5, miss: "777777" }, tests: [ "hidden" ], ingest_error: { a: "hidden" } }
    add(:patch_ci_runs, id: 1, patch_branch_id: 1, github_run_id: 1, payload: payload, ccache_miss: 777_777, has_ingest_error: true)
    add(:patch_ci_runs, id: 2, patch_branch_id: 2, github_run_id: 2, payload: { ingest_error: "hidden" })
    add(:patch_ci_runs, id: 3, patch_branch_id: 1, github_run_id: 3)
    add(:patch_ci_runs, id: 4, patch_branch_id: 1, github_run_id: 4,
                        payload: { ingest_error: "too large", terminal_ingest_error: true, ref_pruned: true, build: { ok: "true" } })
    [ [ nil, nil ], [ 1, nil ], [ 1, 1 ], [ 2, nil ], [ 2, 2 ], [ nil, 2 ] ].each.with_index(1) do |(branch, run), id|
      add(:feed_events, id: id, event_type: "e#{id}", message_id: 1, patch_branch_id: branch, patch_ci_run_id: run, author_person_id: id > 3 ? 7 : 1)
    end

    add(:feature_groups, id: 1, name: "Group", slug: "group")
    add(:feature_group_topics, feature_group_id: 1, topic_id: 1)
    add(:person_affiliations, person_id: 1, company: "ACME")
    add(:patch_ci_repo_states)
    add(:stats_regulars_totals)
    sequences.each { |seq, table, column| @db.exec("SELECT setval('#{seq}', coalesce(max(#{column}), 1)) FROM #{table}") }
    @db.exec("SELECT setval('aliases_id_seq', 1, false), setval('users_id_seq', 1), setval('topics_id_seq', 500)")
    @db.exec("ALTER TABLE topics ADD later_note text DEFAULT 'hidden', ADD later_token uuid DEFAULT gen_random_uuid();
              ALTER TABLE commits ADD later_name text NOT NULL DEFAULT CURRENT_CATALOG;
              ALTER TABLE feature_groups ADD later_number bigint GENERATED BY DEFAULT AS IDENTITY;
              UPDATE feature_groups SET later_number = 777777;
              ALTER TABLE feature_groups ALTER later_number SET GENERATED ALWAYS;
              ALTER TABLE stats_regulars_totals ADD later_count integer;
              UPDATE topics SET later_note = 'hidden too' WHERE id = 1;
              UPDATE stats_regulars_totals SET later_count = 777777")
  end

  it "leaves no private value, count or sequence in the public files" do
    schema = @schema_sql.lines.grep_v(/ later_note /)
    expect(@public_sql.lines.reject { |l| l.start_with?("COPY ") }.grep(HIDDEN)).to be_empty
    expect(schema.grep(/777777|2007-07-07/)).to be_empty
    expect(schema.grep(/^COPY|setval|pg_restore_\w+_stats/)).to be_empty
    expect(@public_sql.scan(/public\.(\w+?)(?:_id_seq)?\b/).flatten & [ *PublicDumpList.private_tables, "later_table" ]).to be_empty
  end

  it "has only the addresses and people of the archive" do
    expect(rows(public_only, "SELECT id, user_id IS NULL, verified_at IS NULL, primary_alias, created_at, updated_at FROM aliases ORDER BY id"))
      .to eq([ 10, 11, 20, 40 ].map { |id| "#{id}|t|t|f|2000-01-01 00:00:00|2000-01-01 00:00:00" })
    expect(rows(public_only, "SELECT id, default_alias_id FROM people ORDER BY id")).to eq(%w[1|11 2|20 4|40 5|])
    expect(rows(public_only, "SELECT DISTINCT created_at, updated_at FROM people")).to eq([ "2000-01-01 00:00:00|2000-01-01 00:00:00" ])
  end

  it "has only the runs that the site shows, with the finish time" do
    expect(rows(public_only, "SELECT id, kind, size, not_a_bug, enhancement, created_at::date, updated_at::date FROM classification_runs ORDER BY id"))
      .to eq([ "1|||||2024-01-01|2024-01-01", "2|feature|large|t|t|2024-01-02|2024-01-02" ])
    expect(rows(public_only, "SELECT id, classification_run_id FROM classification_states ORDER BY id")).to eq(%w[1|1 2|2 3|])
    expect(rows(public_only, "SELECT id, story, model, created_at::date FROM patchset_runs")).to eq([ "2|The story|m|2024-01-01" ])
    expect(rows(public_only, "SELECT id FROM patchset_lineages")).to eq([ "2" ])
  end

  it "has the shown verdicts, and of unlinked commits only what the stats count" do
    expect(rows(public_only, "SELECT id, evidence FROM commit_verdicts ORDER BY id")).to eq(%w[1|seen 2| 3|])
    reviews = rows(public_only, "SELECT reviews FROM commit_verdicts WHERE id < 3 ORDER BY id").map { |r| JSON.parse(r) }
    expect(reviews).to eq([
      [ { "reviewer" => "Rev One", "source" => "trailer", "coverage" => "final", "note" => "looked", "confidence" => 1 },
        { "reviewer" => "Rev Two", "source" => "llm", "coverage" => "earlier", "note" => "suggested" } ],
      [ { "source" => "trailer", "coverage" => "final" }, { "coverage" => "none", "note" => "not assessed" } ]
    ])
    expect(rows(public_only, "SELECT raw_name, raw_email FROM commit_people ORDER BY id")).to eq([ "Ann|ann@example.com", "|", "Bea|", "|" ])
  end

  it "has no lineage-only branches and only the shown CI values" do
    expect(rows(public_only, "SELECT id, length(failure_reason), superseded_by_id, latest_ci_run_id, interrupted_attempts FROM patch_branches")).to eq([ "1|2000||1|0" ])
    expect(rows(public_only, "SELECT id FROM feed_events ORDER BY id")).to eq(%w[1 2 3])
    expect(rows(public_only, "SELECT id, coalesce(payload::text, 'null') FROM patch_ci_runs ORDER BY id"))
      .to eq([ '1|{"build": {"ok": true}, "ccache": {"hit": 5}}', "3|null", '4|{"ingest_error": "too large"}' ])
  end

  it "derives run stats only from fields kept in the public payload" do
    expect(rows(public_only, "SELECT id, ccache_hit, ccache_miss, build_ok, has_ingest_error FROM patch_ci_runs ORDER BY id"))
      .to eq([ "1|5||t|f", "3|||f|f", "4|||f|t" ])
  end

  it "has no reference to a missing row" do
    keys = rows(public_only, <<~SQL)
      SELECT format('SELECT %L FROM %s c WHERE %I IS NOT NULL AND NOT EXISTS (SELECT 1 FROM %s p WHERE p.id = c.%3$I) LIMIT 1',
        conrelid::regclass || '.' || attname, conrelid::regclass, attname, confrelid::regclass)
      FROM pg_constraint JOIN pg_attribute ON attrelid = conrelid AND attnum = conkey[1]
      WHERE contype = 'f'
    SQL
    expect(keys.size).to be > 100
    tables = %w[aliases people classification_runs patchset_runs patch_branches patch_ci_runs]
    ours = keys.select { |k| tables.any? { |t| k.include?("(SELECT 1 FROM #{t} p") } }
    expect(rows(public_only, ours.join(";\n"))).to be_empty
  end

  it "publishes the delivered date, body and type and keeps the repair record private" do
    expect(rows(public_only, "SELECT created_at, encode(convert_to(body,'UTF8'),'hex') FROM messages WHERE id=2"))
      .to eq([ "2025-03-01 01:02:03|64656c6976657265640a" ])
    expect(rows(public_only, "SELECT content_type FROM attachments WHERE message_id=2")).to eq([ "text/plain; charset=utf-8" ])
    expect(rows(public_only, "SELECT outcome FROM mail_repairs")).to be_empty
    expect(rows(full, "SELECT outcome FROM mail_repairs WHERE message_id=2")).to eq([ "repaired" ])
  end

  it "keeps the previous files until rebuild and all outcomes exist in the exported snapshot" do
    before = state
    @db.exec("UPDATE mail_rebuilds SET completed_at = NULL WHERE id = 1")
    expect(dump.last).not_to be_success
    expect(state).to eq(before)
    @db.exec("UPDATE mail_rebuilds SET completed_at = '2007-07-07 07:07:07' WHERE id = 1")
    @db.exec("DELETE FROM mail_repairs WHERE message_id = 1")
    expect(dump.last).not_to be_success
    expect(state).to eq(before)
    markers = @db.exec("SELECT sent_at, sent_via_identity_id FROM messages WHERE id = 1").values.first
    @db.exec("UPDATE messages SET sent_at = NULL, sent_via_identity_id = NULL WHERE id = 1")
    add(:mail_repairs, message_id: 1, outcome: nil)
    expect(dump.last).not_to be_success
    expect(state).to eq(before)
  ensure
    @db.exec_params("UPDATE messages SET sent_at = $1, sent_via_identity_id = $2 WHERE id = 1", markers) if markers
    @db.exec("UPDATE mail_rebuilds SET completed_at = '2007-07-07 07:07:07' WHERE id = 1")
    @db.exec("DELETE FROM mail_repairs WHERE message_id = 1")
    add(:mail_repairs, message_id: 1, outcome: "confirmed")
  end

  it "restores everything with the private file" do
    tables = rows(source, "SELECT relname FROM pg_class WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace ORDER BY 1")
    content = tables.map { |t| "SELECT '#{t}', t::text FROM public.\"#{t}\" t ORDER BY 2" }.join(";\n")
    got, want = rows(full, content), rows(source, content)
    expect([ got - want, want - got ]).to eq([ [], [] ])
    expect(got.size).to eq(want.size)
  end

  it "has no id sequence behind the highest id" do
    expect(rows(full, "SELECT last_value FROM topics_id_seq")).to eq([ "500" ])
    [ public_only, full ].each do |name|
      checks = sequences.map { |seq, table, column| "SELECT '#{seq}' WHERE nextval('#{seq}') <= (SELECT max(#{column}) FROM #{table})" }
      expect(checks.size).to be > 80
      expect(rows(name, "BEGIN;\n#{checks.join(";\n")}")).to be_empty
    end
  end

  it "keeps other sessions from changing a table while it runs" do
    # both dumps, and both parts of the data
    [ [ "pg_dump", "*--snapshot*" ], [ "psql", "*part=p*" ] ].each do |command, pattern|
      migration = %(PATH=#{ENV.fetch('PATH').shellescape} psql -Xq -c "SET lock_timeout = 200" -c "TRUNCATE topic_stars" -c "TRUNCATE release_tags")
      out, status = dump(env: broken(command, pattern, first: migration))
      expect(status).to be_success, out
      expect(out.scan("canceling statement due to lock timeout").size).to eq(4), out
    end
  end

  it "gives up when another session waits for it" do
    before = state
    [ [ "psql", "*part=public*" ], [ "pg_dump", "*--data-only*" ] ].each do |command, pattern|
      migration = %(PATH=#{ENV.fetch('PATH').shellescape} psql -Xq -c "TRUNCATE release_tags" >&2 & sleep 0.5)
      out, status = Timeout.timeout(30) { dump(env: broken(command, pattern, first: migration).merge("LOCK_WAIT_MS" => "500")) }
      expect(status).not_to be_success, out
      expect(state).to eq(before)
      expect(rows(source, "SET lock_timeout = '5s'; SELECT count(*) FROM release_tags")).to eq([ "0" ])
    end
  end

  it "does not run what a function of the database returns" do
    marker = @dir.join("ran")
    @db.exec(<<~SQL)
      CREATE FUNCTION public.format(text, text) RETURNS text LANGUAGE sql AS $$
        SELECT CASE WHEN $1 = 'SELECT %L;' THEN E'\\n\\\\! touch #{marker}\\n' ELSE pg_catalog.format($1, $2) END
      $$
    SQL
    out, status = dump(month: "2028-01")
    expect(marker).not_to exist
    expect(status).to be_success, out
    expect(read("public/public-data-2028-01.sql.gz")).to eq(@public_sql)
  ensure
    @db.exec("DROP FUNCTION IF EXISTS public.format(text, text)")
    files.grep(/2028-01/).each { |f| @dir.join(f).delete }
  end

  it "reads the SQL of the list as it is" do
    list = PublicDumpList::PATH.read.sub("  sender_count\n", "  sender_count\n  name: 'two  spaces'\n").sub("  name\n  email\n", "  email\n")
    out, status = dump(list: list, month: "2026-08")
    expect(status).to be_success, out
    expect(read("public/public-data-2026-08.sql.gz")).to include("two  spaces")
  end

  it "does not change the public file when only an account changes" do
    @db.exec(<<~SQL)
      BEGIN;
      INSERT INTO people (id, created_at, updated_at) VALUES (6, now(), now());
      INSERT INTO aliases (id, person_id, user_id, name, email, created_at, updated_at) VALUES (60, 6, 6, 'New', 'new@example.com', now(), now());
      UPDATE aliases SET user_id = 9, verified_at = now(), primary_alias = NOT primary_alias, updated_at = now() WHERE id IN (10, 20);
      UPDATE people SET default_alias_id = 60, updated_at = now() WHERE id = 1;
      COMMIT;
    SQL
    out, status = dump(month: "2026-11")
    expect(status).to be_success, out
    expect(read("public/public-data-2026-11.sql.gz").lines - @public_sql.lines).to be_empty
    expect(@public_sql.lines - read("public/public-data-2026-11.sql.gz").lines).to be_empty
  end

  describe "the published files" do
    before { dump.then { |out, status| raise out unless status.success? } }

    it "stay as they are when the list does not fit the database" do
      before = state
      [ "private no_such_table", "table no_such_table\n  id", "private users", "what is this" ].each do |line|
        out, status = dump(list: "#{PublicDumpList::PATH.read}\n#{line}\n")
        expect(status).not_to be_success
        expect(out).to include("the list does not fit")
        expect(state).to eq(before)
      end
      out, status = dump(list: PublicDumpList::PATH.read.sub("  sender_count\n", "  sender_counts\n"))
      expect(status).not_to be_success
      expect(out).to include("no such column: aliases.sender_counts")
      expect(state).to eq(before)
      expect(dump(list: "").last).not_to be_success
      expect(state).to eq(before)
    end

    it "stay as they are when a new column needs a value" do
      before = state
      @db.exec("CREATE DOMAIN filled AS text NOT NULL")
      [ "text NOT NULL", "filled" ].each do |type|
        @db.exec("ALTER TABLE mailing_lists ADD later_code #{type}")
        out, status = dump
        expect(status).not_to be_success
        expect(out).to include("needs a value for the public file: mailing_lists.later_code")
        expect(state).to eq(before)
        @db.exec("ALTER TABLE mailing_lists DROP later_code")
      end
    end

    it "stay as they are when a step fails" do
      before = state
      [ [ "pg_dump", "*--schema-only*" ], [ "pg_dump", "*--data-only*" ], [ "psql", "*part=private*" ], [ "gzip", "*" ],
        [ "mv", "*work.tmp/schema\\ *" ], [ "mv", "*work.tmp/public-data\\ *" ], [ "mv", "*work.tmp/list\\ *" ] ].each do |command, pattern|
        out, status = dump(env: broken(command, pattern))
        expect(status).not_to be_success, "#{command} #{pattern}: #{out}"
        expect(state).to eq(before)
      end
      _, status = dump(month: "2027-01", env: broken("mv", "*work.tmp/public-data\\ *"))
      expect(status).not_to be_success
      expect(state).to eq(before)

      newer = PublicDumpList::PATH.read.sub("version 2", "version 3")
      [ [ "comm", "*" ], [ "rm", "*schema-2026-12*" ], [ "rm", "*2026-12.list*" ] ].each do |command, pattern|
        out, status = dump(list: newer, month: "2027-01", env: broken(command, pattern))
        expect(status).not_to be_success, "#{command} #{pattern}: #{out}"
        expect(state).to eq(before)
      end
    end

    it "of other months are removed only when the rules have changed" do
      list = PublicDumpList::PATH.read
      later = list.sub(/^table topics$/, "private later_table\n\n\\0\n  later_note private")
      month = ->(m) { [ "private/public-data-#{m}.list", "public/public-data-#{m}.sql.gz", "public/schema-#{m}.sql.gz" ] }

      expect(dump(list: later, month: "2027-01").last).to be_success
      expect(files).to include(*month["2026-12"], *month["2027-01"])

      { "version" => later.sub("version 2", "version 3"),
        "now private" => later.sub("  sender_count\n", "  sender_count private\n"),
        "now filtered" => later.sub("table topics\n", "table topics\n  rows: id > 0\n") }.each do |name, changed|
        dump(list: later, month: "2027-02")
        expect(files).to include(*month["2027-02"])
        out, status = dump(list: changed, month: "2027-03")
        expect(status).to be_success, "#{name}: #{out}"
        expect(files.grep(%r{public/|list})).to match_array(month["2027-03"])
        expect(files).to include("private/private-data-2027-02.sql.gz")
      end
    end

    it "without a list are removed, and old ones after a year" do
      @dir.join("public/public-data-2026-10.sql.gz").write("x")
      %w[2026-10 2026-09].each { |month| @dir.join("public/schema-#{month}.sql.gz").write("x") }
      private_file = @dir.join("private/private-data-2025-11.sql.gz").tap { |f| f.write("x") }
      File.utime(400.days.ago.to_time, 400.days.ago.to_time, private_file)
      expect(dump.last).to be_success
      expect(files.grep(/2026-10|2026-09|2025-11/)).to be_empty
      expect(files.grep(/2026-12/).map { |f| @dir.join(f).mtime }.uniq.size).to eq(1)
    end
  end
end
