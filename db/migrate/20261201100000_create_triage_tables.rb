class CreateTriageTables < ActiveRecord::Migration[8.0]
  def change
    create_table :triage_runs do |t|
      t.references :topic, null: false, foreign_key: true, index: false
      t.string :status, null: false
      t.string :phase
      t.string :worker
      t.datetime :claimed_at
      t.datetime :started_at
      t.datetime :finished_at
      t.float :duration_s
      t.integer :message_count
      t.bigint :through_message_id
      t.string :model
      t.string :effort
      t.string :prompt_version
      t.integer :input_tokens
      t.integer :cached_input_tokens
      t.integer :output_tokens
      t.jsonb :result
      t.text :error
      t.string :failure_kind
      t.string :held
      t.datetime :released_at
      t.references :released_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.string :verdict
      t.string :repro_status
      t.string :impact
      t.boolean :hardening
      t.boolean :regression
      t.boolean :has_test
      t.references :test_topic, foreign_key: { to_table: :topics, on_delete: :nullify }, index: false
      t.timestamps
    end
    add_index :triage_runs, [ :topic_id, :created_at ]
    add_index :triage_runs, [ :status, :claimed_at ]
    add_index :triage_runs, :held, where: "held IS NOT NULL"

    create_table :triage_files do |t|
      t.references :triage_run, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :name, null: false
      t.string :kind, null: false
      t.binary :body, null: false
      t.integer :byte_size, null: false
      t.timestamps
    end
    add_index :triage_files, [ :triage_run_id, :name ], unique: true

    create_table :triage_checks do |t|
      t.references :topic, null: false, foreign_key: true, index: false
      t.references :triage_run, null: false, foreign_key: { on_delete: :cascade }
      t.string :version, null: false
      t.string :flavor, null: false
      t.string :sha
      t.string :outcome, null: false
      t.jsonb :signature
      t.string :source, null: false, default: "run"
      t.boolean :custom, null: false, default: false
      t.boolean :at_commit, null: false, default: false
      t.datetime :checked_at, null: false
      t.timestamps
    end
    add_index :triage_checks, [ :topic_id, :version, :flavor, :checked_at ]

    create_table :triage_commits do |t|
      t.references :topic, null: false, foreign_key: true, index: false
      t.references :triage_run, null: false, foreign_key: { on_delete: :cascade }
      t.string :role, null: false
      t.string :sha, null: false
      t.string :version
      t.string :found_by, null: false
      t.references :commit, foreign_key: { on_delete: :nullify }
      t.timestamps
    end
    add_index :triage_commits, [ :topic_id, :role ]
    add_index :triage_commits, :sha

    create_table :triage_links do |t|
      t.references :topic, null: false, foreign_key: true, index: false
      t.references :other_topic, null: false, foreign_key: { to_table: :topics }
      t.string :evidence, null: false
      t.string :source, null: false
      t.bigint :triage_run_id
      t.jsonb :details, null: false, default: {}
      t.timestamps
    end
    add_check_constraint :triage_links, "topic_id < other_topic_id", name: "triage_links_ordered"
    add_index :triage_links, [ :topic_id, :other_topic_id ], unique: true

    create_table :triage_holds do |t|
      t.references :topic, null: false, foreign_key: true, index: false
      t.string :reason, null: false, default: "security"
      t.bigint :triage_run_id
      t.string :decision
      t.datetime :decided_at
      t.references :decided_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.timestamps
    end
    add_index :triage_holds, :topic_id, unique: true, where: "decided_at IS NULL", name: "index_triage_holds_active_on_topic_id"
    add_index :triage_holds, [ :topic_id, :decision ]

    create_table :triage_requests do |t|
      t.references :topic, null: false, foreign_key: true, index: false
      t.references :requested_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.references :triage_run, foreign_key: { on_delete: :nullify }, index: false
      t.timestamps
    end
    add_index :triage_requests, :topic_id, unique: true, where: "triage_run_id IS NULL", name: "index_triage_requests_open_on_topic_id"
  end
end
