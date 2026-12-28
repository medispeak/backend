# Finds the scribe session a v2 request may act on, under either credential.
module SessionScoped
  extend ActiveSupport::Concern

  private

  def account_sessions
    ScribeSession.where(account: current_account)
  end

  # An account token scopes to the account (a foreign id 404s); a session token
  # can only ever reach the single session its `sid` names.
  def find_session(id = params[:id])
    session =
      if current_api_token
        account_sessions.find_by(id: id)
      elsif current_session_claims && current_session_claims["sid"].to_s == id.to_s
        ScribeSession.find_by(id: current_session_claims["sid"])
      end
    unless session
      render_error(code: "session_not_found", message: "Scribe session not found", status: :not_found)
      return nil
    end
    session
  end

  # Renders the shared 410 session_expired envelope and returns true when the
  # session has passed its expiry, so callers can guard with
  # `return if reject_expired(session)`.
  def reject_expired(session)
    return false unless session.expired?

    render_error(code: "session_expired", message: "Scribe session has expired", status: :gone)
    true
  end
end
