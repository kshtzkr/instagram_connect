module InstagramConnect
  # Banks a stored webhook delivery off the request path.
  #
  # The argument is a receipt id, never the payload: message text has no
  # business sitting in a queue's job rows. A hash with an "entry" key is the
  # shape versions before 0.4 enqueued, and is still run as it always was so a
  # deploy does not strand jobs already queued.
  class IngestJob < ApplicationJob
    queue_as :default
    # Old-shape jobs carry customer messages in their arguments.
    self.log_arguments = false

    def perform(payload)
      return Ingest.call(payload: payload) unless payload.key?("receipt_id")

      receipt = WebhookReceipt.find_by(id: payload["receipt_id"])
      receipt.ingest! if receipt&.claim!
    end
  end
end
