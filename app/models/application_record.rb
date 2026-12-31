class ApplicationRecord < ActiveRecord::Base
  primary_abstract_class

  # Wrap the entire callback chain, including after_save and after_destroy.
  # Validation precedes create_or_update. Destroy guards opt back into the limit.
  def destroy = apply_web_change { super }

  private

  def create_or_update(...) = apply_web_change { super }

  def apply_web_change(&block)
    if WebDatabaseBudget.current&.model_writes
      WebDatabaseBudget.current.mark_write(self.class.connection.current_transaction)
      WebDatabaseBudget.authorized(&block)
    else
      yield
    end
  end
end
