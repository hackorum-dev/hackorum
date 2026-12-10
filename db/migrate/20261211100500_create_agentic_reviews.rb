class CreateAgenticReviews < ActiveRecord::Migration[8.0]
  def change
    create_table :agentic_reviewers do |t|
      t.references :user, null: false, foreign_key: true
      t.string :name, null: false
      t.string :homepage_url
      t.jsonb :category_colors, null: false, default: {}
      t.datetime :disabled_at
      t.references :disabled_by, foreign_key: { to_table: :users }
      t.timestamps
      t.index "lower(name)", unique: true, name: "index_agentic_reviewers_on_lower_name"
    end

    create_table :agentic_reviews do |t|
      t.references :agentic_reviewer, null: false, foreign_key: true
      t.references :message, null: false, foreign_key: true
      t.string :url, null: false
      t.string :verdict
      t.string :verdict_color
      t.jsonb :counts, null: false, default: []
      t.string :color, null: false
      t.datetime :reviewed_at, null: false
      t.datetime :submitted_at, null: false
      t.datetime :edited_at
      t.datetime :hidden_at
      t.references :hidden_by, foreign_key: { to_table: :users }
      t.timestamps
      t.index [ :agentic_reviewer_id, :message_id ], unique: true
    end

    create_table :agentic_review_findings do |t|
      t.references :agentic_review, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.integer :position, null: false
      t.string :fid
      t.string :category, null: false
      t.string :color, null: false
      t.string :text, null: false
      t.string :url
      t.string :status, null: false, default: "open"
      t.index [ :agentic_review_id, :position ]
    end

    add_reference :api_tokens, :agentic_reviewer, foreign_key: true
  end
end
