# frozen_string_literal: true

class Admin::UsersController < Admin::BaseController
  PER_PAGE = 50

  before_action :set_user, only: [ :toggle_admin, :new_email, :confirm_email, :add_email ]

  def active_admin_section
    :users
  end

  def index
    @query = params[:q].to_s.strip
    scope = User.active.includes(person: [ :default_alias, :aliases ])
    scope = scope.matching(@query) if @query.present?

    @users_total_count = scope.count
    @users = scope.order(created_at: :desc).page(params[:page]).per(PER_PAGE)
  end

  def toggle_admin
    if @user == current_user
      return redirect_to admin_users_path, alert: "You cannot change your own admin status."
    end

    @user.update!(admin: !@user.admin?)
    redirect_to admin_users_path, notice: "#{@user.username || 'User'} is #{@user.admin? ? 'now' : 'no longer'} an admin."
  end

  def new_email
  end

  def confirm_email
    @email = params[:email].to_s.strip.downcase
    if @email.blank?
      return redirect_to new_email_admin_user_path(@user), alert: "Email address is required."
    end

    @existing_aliases = Alias.by_email(@email)
    @owned_by_other = Alias.claimed_by_other?(@email, @user)
  end

  def add_email
    email = EmailNormalizer.normalize(params[:email].is_a?(String) ? params[:email] : nil)
    if email.blank?
      return redirect_to admin_users_path, alert: "Email address is required."
    end

    outcome = nil
    EmailClaimLock.with_lock(email, target_user: @user) do |normalized_email|
      if Alias.claimed_by_other?(normalized_email, @user)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      person = @user.person || Person.create!
      @user.update!(person_id: person.id) if @user.person_id.nil?

      aliases = Alias.by_email(normalized_email)
      if aliases.exists?
        aliases.find_each do |al|
          person.attach_alias!(al, user: @user)
          al.update_columns(verified_at: Time.current)
        end

        AdminEmailChange.create!(
          performed_by: current_user,
          target_user: @user,
          email: normalized_email,
          aliases_attached: aliases.count,
          created_new_alias: false
        )
      else
        al = Alias.create!(person: person, user: @user, name: normalized_email, email: normalized_email, verified_at: Time.current)
        person.update!(default_alias_id: al.id) if person.default_alias_id.nil?

        AdminEmailChange.create!(
          performed_by: current_user,
          target_user: @user,
          email: normalized_email,
          aliases_attached: 0,
          created_new_alias: true
        )
      end

      UserToken.consume_for_email!(normalized_email)
      outcome = :ok
    end

    if outcome == :claimed
      return redirect_to admin_users_path, alert: "Email is linked to another account. Cannot associate."
    end

    redirect_to admin_users_path, notice: "Email #{email} has been associated with #{@user.username || 'the user'}."
  end

  private

  def set_user
    @user = User.find(params[:id])
  end
end
