require "net/http"
require "openssl"
require "socket"
require "timeout"

module InstagramConnect
  # Raised before any of a request is written: the connection was never made,
  # so nothing reached the other side and the call is safe to make again.
  CONNECT_ERRORS = [
    Net::OpenTimeout, Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, SocketError
  ].freeze

  # What a network call can raise once the request is under way. Any of these
  # leaves the outcome unknown: the other side may have acted on it.
  TRANSPORT_ERRORS = [
    Timeout::Error, Errno::ECONNRESET, Errno::EPIPE, Errno::ETIMEDOUT,
    EOFError, IOError, OpenSSL::SSL::SSLError
  ].freeze

  # Base class for every error raised by the gem.
  class Error < StandardError; end

  # Raised when the gem is misconfigured — an unknown auth_path, or a required
  # secret (app_id / app_secret / verify_token) missing at the point of use.
  class ConfigurationError < Error; end

  # Raised when the Meta Graph API returns a non-success response. Carries the
  # HTTP status, Meta's application-level error code, and any retry hint so
  # callers (and the Result object) can react without re-parsing the body.
  class ApiError < Error
    attr_reader :status, :error_code, :retry_after

    def initialize(message, status: nil, error_code: nil, retry_after: nil)
      super(message)
      @status = status
      @error_code = error_code
      @retry_after = retry_after
    end
  end

  # Raised when an inbound webhook fails HMAC signature verification.
  class SignatureError < Error; end

  # The stored token could not be decrypted with this process's encryption
  # keys, so it is an envelope rather than a token. Raised before any Graph
  # call, because sending it produces only Meta's opaque "Cannot parse access
  # token" with no hint that the cause is local.
  class TokenUnreadableError < Error; end
end
