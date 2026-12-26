module InstagramConnect
  # Receives Meta webhooks. Inherits ActionController::Base directly (not the
  # engine ApplicationController) so it bypasses the host's session auth and
  # CSRF, and instead authenticates the GET handshake by verify_token and the
  # POST body by HMAC signature. ACKs fast and hands persistence to a job.
  class WebhooksController < ActionController::Base
    skip_forgery_protection

    # Rails 8 ships `rate_limit`; on 7.1 it's absent, so guard it. The false
    # branch can't execute under a Rails 8 test run.
    # simplecov:disable
    # :nocov:
    if respond_to?(:rate_limit)
      rate_limit to: 300, within: 1.minute, by: -> { request.remote_ip }, name: "instagram_connect_webhook"
    end
    # :nocov:
    # simplecov:enable

    # GET — Meta's subscription verification handshake.
    def verify
      if valid_verification?
        render plain: params["hub.challenge"].to_s
      else
        head :forbidden
      end
    end

    # POST — a batch of events. Verify the signature, store the delivery, and
    # only then acknowledge it. Meta does not re-send what it was told arrived,
    # so the 200 must not go out before the events are somewhere durable.
    def receive
      unless SignatureVerifier.valid?(raw_body: request.raw_post, signature: request.headers["X-Hub-Signature-256"])
        return head :unauthorized
      end
      return head :bad_request unless parse_json(request.raw_post).is_a?(Hash)

      receipt = WebhookReceipt.create!(payload: request.raw_post.dup.force_encoding(Encoding::UTF_8),
                                       received_at: Time.current)
      enqueue(receipt)
      head :ok
    end

    private

    # The receipt is committed, so a queue that cannot take the job costs time
    # rather than the event: ReplayEventsJob recovers it.
    def enqueue(receipt)
      IngestJob.perform_later("receipt_id" => receipt.id)
    rescue StandardError => e
      InstagramConnect.configuration.logger&.error(
        "[instagram_connect] receipt=#{receipt.id} stored but not enqueued: #{e.class}"
      )
    end

    # Runs before Rails reads the body for its request log — the only point
    # early enough to bound it. The same hook keeps message text out of the
    # logged parameters, for this controller only.
    def process_action(*)
      request.set_header("action_dispatch.parameter_filter",
                         Array(request.get_header("action_dispatch.parameter_filter")) + [ "entry" ])
      return head(413) unless bound_body

      super
    end

    # Enforced on the bytes actually read: a chunked request carries no
    # Content-Length, so that header is a shortcut, never the check. Reading
    # one byte past the limit is what proves the body is too large.
    #
    # The header is read from the env, not through request.content_length:
    # for a chunked request Rails answers that by reading the whole body.
    def bound_body
      limit = InstagramConnect.configuration.webhook_max_bytes.to_i
      return false if request.get_header("CONTENT_LENGTH").to_i > limit

      request.set_header("RAW_POST_DATA", request.get_header("RAW_POST_DATA") || read_stream(limit + 1))
      request.get_header("RAW_POST_DATA").bytesize <= limit
    end

    def read_stream(bytes)
      stream = request.body_stream || StringIO.new
      stream.rewind if stream.respond_to?(:rewind)
      stream.read(bytes).to_s
    end

    def valid_verification?
      token = InstagramConnect.configuration.verify_token.to_s
      return false if token.empty?

      params["hub.mode"] == "subscribe" &&
        ActiveSupport::SecurityUtils.secure_compare(params["hub.verify_token"].to_s, token)
    end

    def parse_json(raw)
      JSON.parse(raw.to_s)
    rescue JSON::ParserError
      nil
    end
  end
end
