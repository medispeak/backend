require "openssl"
require "base64"

module Llm
  # Mints short-lived OAuth2 access tokens from a Google service-account key
  # (the JWT-bearer flow, RFC 7523) so Vertex AI / Cloud Speech calls need no
  # extra gem. The key JSON is the provider's api_key.
  #
  # Tokens are memoized in-process only: they are bearer credentials, so they
  # are kept out of Rails.cache (which persists to the database).
  class GoogleAccessToken
    SCOPE = "https://www.googleapis.com/auth/cloud-platform".freeze
    # Fixed rather than read from the key file, so a tampered key cannot make
    # the server post a signed assertion to an arbitrary host.
    TOKEN_URL = "https://oauth2.googleapis.com/token".freeze
    LIFETIME = 3600
    REFRESH_MARGIN = 300

    CACHE = {}
    LOCK = Mutex.new

    def self.fetch(credentials_json)
      new(credentials_json).fetch
    end

    # The key's project_id, used as the default Vertex project.
    def self.project_id(credentials_json)
      new(credentials_json).credentials["project_id"]
    end

    def initialize(credentials_json)
      @credentials_json = credentials_json
    end

    def fetch
      key = cache_key
      LOCK.synchronize do
        cached = CACHE[key]
        return cached[:token] if cached && cached[:expires_at] > now + REFRESH_MARGIN

        token, ttl = request_token
        CACHE[key] = { token: token, expires_at: now + ttl }
        token
      end
    end

    def credentials
      @credentials ||= begin
        parsed = JSON.parse(decoded_json)
        unless parsed.is_a?(Hash) && parsed["client_email"].present? && parsed["private_key"].present?
          raise Llm::Error, "Google service-account key must contain client_email and private_key"
        end

        parsed
      rescue JSON::ParserError
        raise Llm::Error, "Google service-account key is not valid JSON"
      end
    end

    private

    # The key may be stored as raw JSON or base64 of it (the form it is
    # usually kept in as an environment variable).
    def decoded_json
      text = @credentials_json.to_s.strip
      text.start_with?("{") ? text : Base64.decode64(text)
    end

    def cache_key
      OpenSSL::Digest::SHA256.hexdigest("#{credentials['client_email']}\0#{credentials['private_key']}")
    end

    # Wall-clock seconds matching OAuth token expiry (CLOCK_MONOTONIC pauses
    # across host/VM sleep and can serve an already-expired token on wake).
    def now
      Time.now.to_i
    end

    def request_token
      response = Faraday.new do |f|
        f.request :url_encoded
        f.response :json
        f.response :raise_error
        f.options.timeout = 15
      end.post(TOKEN_URL, grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: assertion)

      body = response.body
      raise Llm::BadResponse, "Google token endpoint returned no access_token" unless body.is_a?(Hash) && body["access_token"].present?

      [ body["access_token"], body["expires_in"].to_i.positive? ? body["expires_in"].to_i : LIFETIME ]
    rescue Faraday::TimeoutError
      raise Llm::Timeout, "Google token request timed out"
    rescue Faraday::Error => e
      status = e.response.is_a?(Hash) ? e.response[:status] : nil
      raise Llm::Timeout, "Google token request timed out" if status == 408
      raise Llm::RateLimited, "Google token request rate limited" if status == 429

      raise Llm::BadResponse, "Google token request failed#{status ? " (status #{status})" : ''}"
    end

    def assertion
      issued = Time.now.to_i
      claims = {
        iss: credentials["client_email"], scope: SCOPE, aud: TOKEN_URL,
        iat: issued, exp: issued + LIFETIME
      }
      signing_input = [ { alg: "RS256", typ: "JWT" }, claims ].map { |part| b64(part.to_json) }.join(".")
      key = OpenSSL::PKey::RSA.new(credentials["private_key"])
      "#{signing_input}.#{b64(key.sign('SHA256', signing_input))}"
    rescue OpenSSL::PKey::PKeyError
      raise Llm::Error, "Google service-account private_key is not a valid RSA key"
    end

    def b64(data)
      Base64.urlsafe_encode64(data, padding: false)
    end
  end
end
