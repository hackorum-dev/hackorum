require "active_record/connection_adapters/postgresql_adapter"

ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.prepend(WebDatabaseBudget::Adapter)
ActiveRecord::ConnectionAdapters::TransactionManager.prepend(WebDatabaseBudget::Transactions)
