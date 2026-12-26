module InstagramConnect
  # Recovers messages a worker claimed and then abandoned.
  #
  # SendMessageJob moves a message from pending to sending before it calls
  # Meta. A worker killed after that (out of memory, a deploy, a lost node)
  # leaves the row sending for ever, with no error and nothing to retry.
  #
  # This is a recovery operation a host has to run: nothing in the gem
  # schedules it. Run it every ten minutes from whatever scheduler the host
  # has, or by hand. Without it such a message stays sending.
  #
  # It never sends anything. Each such message is marked failed with the
  # reason "stalled", because the worker may have died after Meta accepted it:
  # whether to send again is an operator's decision, never this job's. If
  # Meta's echo for it arrives, before or after, the message is marked sent.
  # Safe to run from several processes at once; the write is conditional.
  class StaleSendsJob < ApplicationJob
    queue_as :default

    def perform
      Message.stale_sending.find_each do |message|
        stalled = Message.stale_sending.where(id: message.id).update_all(
          status: "failed", failure_reason: "stalled",
          error_message: SendMessageJob::STALLED, updated_at: Time.current
        )
        message.reload.broadcast_refresh if stalled == 1
      end
    end
  end
end
