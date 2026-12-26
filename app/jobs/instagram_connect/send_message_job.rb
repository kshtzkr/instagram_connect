module InstagramConnect
  # Sends one pending outbound Message via the Graph API, at most once.
  #
  # The claim is an atomic UPDATE from pending to sending, so a duplicate
  # enqueue cannot double-send. Everything after it keeps an at-most-once bias:
  # on any doubt the message is marked failed for an operator to retry
  # deliberately, never resent automatically. A duplicate message reaching a
  # customer is worse than a visible failure.
  #
  # Every call to Meta is recorded as a MessageSend before it is made. Meta
  # gives no idempotency key for a send, so when its answer is lost the only
  # way to learn what happened is the echo it delivers over the webhook, and
  # that row is what the echo is matched against.
  class SendMessageJob < ApplicationJob
    queue_as :default

    STALLED = "Send stalled: Instagram may already have received this. " \
              "Check the thread before retrying.".freeze
    NOT_SENT = "Instagram could not be reached, so nothing was sent.".freeze

    def perform(message_id)
      claimed = Message.where(id: message_id, status: "pending")
                       .update_all(status: "sending", updated_at: Time.current)
      return unless claimed == 1

      message = Message.find(message_id)
      # The claim was callback-free, so a host rendering this thread live needs
      # telling before the send starts rather than after it finishes.
      message.broadcast_refresh

      conversation = message.conversation

      # Meta rejects a send on a thread another app owns, and the error it
      # returns says nothing useful about why. Refusing here names the reason.
      if conversation.controlled_elsewhere?
        return fail_message(message, "thread_controlled_elsewhere",
                            "Another app currently has control of this conversation.")
      end

      tag = MessagingWindow.new(last_inbound_at: conversation.last_inbound_at).send_tag
      if tag == :blocked
        return fail_message(message, "outside_messaging_window",
                            "The reply window has closed; the customer must message again.")
      end

      deliver(message, conversation, tag)
    rescue InstagramConnect::TokenUnreadableError => e
      # The generic ApplicationJob rescue logs and stops — right for a sync
      # job, wrong here: this job has already claimed the message into
      # "sending", and swallowing the error leaves that bubble spinning
      # forever with nothing to retry. The operator must see it fail, with
      # the real reason on it.
      fail_message(message, "token_unreadable", e.message)
    end

    private

    def deliver(message, conversation, tag)
      client = conversation.account.client

      # The attachment goes first, so the customer sees the photo and then the
      # words about it — the order the operator wrote them in. Sent by
      # reference: attachment_upload_id is Meta's reusable id, so the same file
      # is uploaded once however many threads it is sent to.
      if message.attachment_upload_id.present? && !message.attachment_delivered?
        delivered = transmit(message, MessageSend::ATTACHMENT) do
          client.send_attachment(recipient_id: conversation.igsid,
                                 attachment_id: message.attachment_upload_id, tag: tag)
        end
        return unless delivered

        message.update!(attachment_delivered_at: Time.current)
      end

      # Resume rather than restart. A worker killed mid-fan-out has already
      # delivered the earlier parts, and re-sending them repeats text the
      # customer can already see.
      message.text_parts.each_with_index.drop(message.delivered_parts_count).each do |part, index|
        delivered = transmit(message, index) do
          client.send_text(recipient_id: conversation.igsid, text: part, tag: tag)
        end
        return unless delivered

        message.update!(delivered_parts_count: index + 1)
      end

      message.update!(status: "sent", message_tag: tag)
      message.broadcast_refresh
      message
    end

    # One call to Meta, recorded before it is made. True when this part has
    # reached the customer; otherwise the message has been failed.
    def transmit(message, part)
      # An echo may have confirmed this part since the attempt that stalled.
      return true if message.sends.confirmed.exists?(part: part)

      send = MessageSend.open(message, part)
      begin
        result = yield
      rescue *CONNECT_ERRORS => e
        # The connection was never made, so Meta received nothing.
        send.close!("not_sent", error_code: e.class.name)
        return fail_message(message, "network_error", NOT_SENT)
      rescue *TRANSPORT_ERRORS => e
        return unanswered(message, send, e)
      end
      return refused(message, send, result) unless result.success?

      send.close!("sent", ig_message_id: result.id)
      message.adopt_meta_id(result.id)
      true
    end

    # The request left and no answer came back. Meta may have delivered it, and
    # only its echo can say. Nothing here ever sends it a second time.
    def unanswered(message, send, error)
      if send.reload.ig_message_id.present?
        # The echo arrived while the call was still waiting: delivered.
        send.close!("sent")
        message.adopt_meta_id(send.ig_message_id)
        return true
      end

      send.close!("unknown", error_code: error.class.name)
      fail_message(message, "stalled", STALLED)
      # An echo can land between the check above and the write just made.
      message.settle_from_sends!
    end

    def refused(message, send, result)
      send.close!("error", error_code: result.error_code&.to_s)
      fail_message(message, result.error_code&.to_s, result.error_message)
    end

    def fail_message(message, reason, error)
      message.update!(status: "failed", failure_reason: reason, error_message: error)
      message.broadcast_refresh
      nil
    end
  end
end
