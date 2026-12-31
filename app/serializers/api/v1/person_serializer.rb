module Api
  module V1
    class PersonSerializer < BaseSerializer
      STATS = %i[
        messages_sent messages_sent_hidden threads_started threads_started_hidden
        threads_joined threads_joined_hidden patches_sent patch_threads
        first_message_at last_message_at
      ].freeze

      PRELOAD = [ :default_alias, :aliases, :user ].freeze

      def brief
        email = record.public_email
        profile_param = record.public_profile_param
        {
          id: record.id,
          name: record.display_name,
          email: email,
          url: email && api_url("/people/#{ERB::Util.url_encode(email)}"),
          html_url: profile_param && site_url(routes.person_path(profile_param))
        }
      end

      def full
        stats = ProfileStats.new(record.id, sources: CommitPerson::CREDIT_SOURCES)
        brief.merge(
          aliases: record.aliases.with_sent_messages.order(:email, :id).pluck(:name, :email)
                         .map { |name, email| { name: name, email: email } },
          contributor_type: record.contributor_type,
          contributor_badge: record.contributor_badge,
          stats: STATS.index_with { |name| stats.public_send(name) }
        )
      end
    end
  end
end
