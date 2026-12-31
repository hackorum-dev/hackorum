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
    Person.preload_public_visibility(@users.filter_map(&:person))
  end

  def toggle_admin
    if @user == current_user
      return redirect_to admin_users_path, alert: "You cannot change your own admin status."
    end

    change_account(@user, admins: true) do |authorized|
      authorized.call
      @user.update!(admin: !@user.admin?)
    end
    redirect_to admin_users_path, notice: "#{@user.username || 'User'} is #{@user.admin? ? 'now' : 'no longer'} an admin."
  end

  def new_email
  end

  def confirm_email
    @email = EmailNormalizer.normalize(params[:email].is_a?(String) ? params[:email] : nil)
    if @email.blank?
      return redirect_to new_email_admin_user_path(@user), alert: "Email address is required."
    end

    @existing_aliases = Alias.by_email(@email).includes(:user, person: :contributor_memberships)
    @owned_by_other = Alias.claimed_by_other?(@email, @user)
    @blocked_archive_people = if @owned_by_other
      []
    else
      ArchivePersonClaim.admin_confirm_blockers(@email, exclude_person_id: @user.person_id)
    end
  end

  def add_email
    email = EmailNormalizer.normalize(params[:email].is_a?(String) ? params[:email] : nil)
    if email.blank?
      return redirect_to admin_users_path, alert: "Email address is required."
    end

    outcome = nil
    EmailClaimLock.with_lock(email, target_user: @user, actor: current_user) do |normalized_email, authorized|
      verify_access!(confirmed: true, admin: true)

      unless @user.active?
        outcome = :inactive_target
        raise ActiveRecord::Rollback
      end

      if Alias.claimed_by_other?(normalized_email, @user)
        outcome = :claimed
        raise ActiveRecord::Rollback
      end

      status, unguarded_people = ArchivePersonClaim.locked_prepare_admin!(
        normalized_email,
        exclude_person_id: @user.person_id
      )
      if status != :ok
        outcome = status
        raise ActiveRecord::Rollback
      end

      authorized.call
      AccessNotice.new(@user).address_added(normalized_email, by_admin: true) unless @user.verified_address?(normalized_email)
      person = @user.person || Person.create!
      @user.update!(person_id: person.id) if @user.person_id.nil?

      unguarded_people.each { |other_person| person.absorb!(other_person) }

      aliases = Alias.by_email(normalized_email)
      if aliases.exists?
        now = Time.current
        aliases_count = 0
        aliases.find_each do |al|
          al.update!(user_id: @user.id, verified_at: now)
          aliases_count += 1
        end
        ArchivePersonClaim.initialize_default_alias_if_nil!(person, normalized_email)

        AdminEmailChange.create!(
          performed_by: current_user,
          target_user: @user,
          email: normalized_email,
          aliases_attached: aliases_count,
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

    case outcome
    when :inactive_target
      return redirect_to admin_users_path, alert: "Cannot associate email with an account that is not active."
    when :claimed
      return redirect_to admin_users_path, alert: "Email is linked to another account. Cannot associate."
    when :inactive_user_conflict
      return redirect_to admin_users_path, alert: ArchivePersonClaim::ADMIN_INACTIVE_USER_ALERT
    when :guarded_refused
      return redirect_to admin_users_path, alert: ArchivePersonClaim::ADMIN_GUARDED_PERSON_ALERT
    end

    redirect_to admin_users_path, notice: "Email #{email} has been associated with #{@user.username || 'the user'}."
  rescue ActiveRecord::Deadlocked
    redirect_to admin_users_path, alert: "Could not associate email due to a concurrent update. Please try again."
  end

  private

  def access_page
    action_name == "add_email" ? new_email_admin_user_path(@user) : admin_users_path
  end

  def set_user
    @user = User.find(params[:id])
  end
end
