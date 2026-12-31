module Api
  module V1
    class MeSerializer
      def initialize(context)
        @context = context
      end

      def full
        user = @context.user
        token = @context.token
        person = user.person
        Person.preload_public_visibility([ person ]) if person
        {
          username: user.username,
          person: (PersonSerializer.new(person, @context).brief if person&.public_profile?),
          emails: user.aliases.where.not(verified_at: nil).distinct.order(:email).pluck(:email),
          features: Feature::NAMES.select { |name| @context.feature?(name) },
          send_authorized: user.can_send_email?,
          token: { name: token.name, created_at: token.created_at, expires_at: token.expires_at }
        }
      end
    end
  end
end
