module BotAccount
  Error = Class.new(StandardError)

  # never adopt a real account; the name may be held only by the system or the bot
  def self.ensure!(username)
    user = User.where("lower(username) = ?", username).first
    if user && (user.username != username || user.person_id || user.password_digest || user.identities.exists?)
      raise Error, "user #{user.id} (#{user.username}) holds #{username} and looks like a real account; " \
                   "rename it before running setup"
    end

    reservation = NameReservation.find_by(name: username)
    system = reservation && reservation.owner_type == "System" && reservation.owner_id.zero?
    ours = reservation && user && reservation.owner_type == "User" && reservation.owner_id == user.id
    if reservation && !system && !ours
      raise Error, "#{username} is reserved by #{reservation.owner_type} #{reservation.owner_id}; free it before running setup"
    end

    User.transaction do
      reservation.destroy! if system
      user ||= User.create!(username:, verified_at: Time.current)
      NameReservation.reserve!(name: username, owner: user)
      user
    end
  end
end
