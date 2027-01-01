class MessageBatchVersion < ApplicationRecord
  def self.current(topic_id)
    uncached { where(topic_id: topic_id).pick(:token) } ||
      OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "message_batch_v2:#{topic_id}")[0, 32]
  end

  def self.change!(topic_ids)
    upsert_all(topic_ids.sort.map { |id| { topic_id: id, token: SecureRandom.hex(16) } }, unique_by: :topic_id)
  end
end
