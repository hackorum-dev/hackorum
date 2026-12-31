module Gmail
  class TransientError < StandardError; end
  class PermanentError < StandardError; end
  # request may have reached gmail; a retry can send twice
  class UncertainError < StandardError; end
  # google dropped the grant, the tokens here are gone too
  class AuthRevokedError < PermanentError; end
  # no access token, for a reason that is not the user's grant
  class TokenRefusedError < PermanentError; end
  # 401, the access token is not valid any more
  class UnauthorizedError < PermanentError; end
  # 403 from Gmail almost always means the OAuth grant is missing the
  # gmail.send scope, not that the token is revoked. Treat it as a permanent
  # send failure but do NOT wipe refresh_token; the user can re-grant the
  # missing scope without redoing the full OAuth dance.
  class ScopeError < PermanentError; end
end
