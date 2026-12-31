# frozen_string_literal: true

class Admin::BaseController < ApplicationController
  layout "admin"

  before_action :require_admin

  helper_method :active_admin_section

  def active_admin_section
    :dashboard
  end

  private

  def require_admin
    return refuse_admin unless current_admin?

    allow_model_writes
  end

  # Under the locks of both accounts, only as long as the other one is active.
  def change_account(account, confirmed: true, **options)
    change_access(account, confirmed:, admin: true, **options) do |authorized|
      raise AccountAccess::Refused, "This account is not active." unless account.active?

      yield authorized
    end
  end
end
