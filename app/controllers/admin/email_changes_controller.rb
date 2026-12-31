# frozen_string_literal: true

class Admin::EmailChangesController < Admin::BaseController
  def active_admin_section
    :email_changes
  end

  def index
    @email_changes = AdminEmailChange.includes(performed_by: { person: :default_alias },
                                               target_user: { person: :default_alias })
                                     .order(created_at: :desc)
                                     .limit(100)
                                     .to_a
    Person.preload_public_visibility(@email_changes.filter_map { |c| c.target_user&.person })
  end
end
