module PersonProfileScope
  extend ActiveSupport::Concern

  included do
    before_action :load_person
  end

  private

  def load_person
    @person = find_person
    Person.preload_public_visibility([ @person ])
    @primary_alias = @person.avatar_alias
    @public_email_alias = @person.public_email_alias
    @aliases = @person.aliases.with_sent_messages.order(:email)
    @profile_email = @person.public_profile_param
  end

  def find_person
    email_param = params[:email].to_s
    person = Person.find_public_by_email(email_param)
    return Person.includes(:aliases, :default_alias, :user).find(person.id) if person

    if email_param.match?(/\A\d+\z/)
      person = Person.includes(:aliases, :default_alias, :user).find_by(id: email_param)
      return person if person&.public_profile?
    end

    raise ActiveRecord::RecordNotFound
  end

  def activity_person_ids
    @person.id
  end
end
