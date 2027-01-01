class CreateMailStatsRefreshes < ActiveRecord::Migration[8.0]
  def change
    create_table :mail_stats_refreshes do |t|
      t.string :name, null: false, index: { unique: true, where: "name = 'cache'" }
      t.string :token, null: false
    end
  end
end
