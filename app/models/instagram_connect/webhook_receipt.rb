module InstagramConnect
  # One verified webhook delivery, held from the moment it is acknowledged
  # until every event in it is on the ledger. See the migration for why.
  #
  # A receipt is an outbox entry, not a record: it is deleted as soon as its
  # ingest returns, and kept only while something still has to happen to it.
  class WebhookReceipt < ApplicationRecord
    self.table_name = "instagram_connect_webhook_receipts"
    # Keeps the payload out of #inspect, and so out of error pages and logs.
    self.filter_attributes += [ :payload ]

    # How long a runner may hold a receipt before another may take it.
    LEASE = 15 * 60
    # A receipt nobody has claimed for this long has lost its job.
    OVERDUE_AFTER = 5 * 60
    MAX_ATTEMPTS = 5
    # Past this age a recovered receipt no longer triggers host callbacks.
    CALLBACK_WINDOW = 24 * 60 * 60

    # Waiting on recovery: its job never ran, or the runner holding it died.
    scope :overdue, lambda {
      now = Time.current
      where(attempts: ...MAX_ATTEMPTS)
        .where("(claimed_at IS NULL AND received_at < ?) OR claimed_at < ?", now - OVERDUE_AFTER, now - LEASE)
    }
    # Failed every attempt. Kept for inspection, never retried automatically.
    scope :dead, lambda {
      where(attempts: MAX_ATTEMPTS..).where("claimed_at IS NULL OR claimed_at < ?", Time.current - LEASE)
    }

    # Takes the receipt for this runner, or returns false if another holds it.
    # One conditional UPDATE, so any number of jobs and recovery runs can race
    # for the same row and exactly one proceeds.
    def claim!
      now = Time.current
      self.class.where(id: id).where("claimed_at IS NULL OR claimed_at < ?", now - LEASE)
          .update_all([ "claimed_at = ?, attempts = attempts + 1, updated_at = ?", now, now ]) == 1
    end

    # Banks the receipt's events and removes it. Only a clean return deletes:
    # on any error the claim is released and the row stays for another attempt.
    def ingest!(config = InstagramConnect.configuration)
      Ingest.call(payload: JSON.parse(payload), config: config)
      delete
    rescue StandardError => e
      update_columns(claimed_at: nil, last_error: e.class.name, updated_at: Time.current)
      raise
    end

    # Puts a dead receipt back in line, once whatever broke it is fixed.
    def requeue!
      update_columns(claimed_at: nil, attempts: 0, last_error: nil, updated_at: Time.current)
    end

    def past_callback_window?
      received_at < Time.current - CALLBACK_WINDOW
    end

    # Runs every overdue receipt. Safe to call from several processes at once.
    def self.recover(config: InstagramConnect.configuration, limit: 500)
      purge(config.webhook_receipt_retention)

      overdue.order(:id).limit(limit).each do |receipt|
        next unless receipt.claim!

        receipt.ingest!(receipt.past_callback_window? ? without_callbacks(config) : config)
      rescue StandardError => e
        config.logger&.error("[InstagramConnect] receipt=#{receipt.id} recovery failed: #{e.class}")
      end
    end

    # Retention for dead receipts: ones that failed every attempt. nil keeps
    # them for ever. A receipt that has merely waited, however long, is never
    # purged — it has not been tried, and recovery still owes it a run.
    def self.purge(retention)
      dead.where(received_at: ...(Time.current - retention)).delete_all if retention
    end

    # A webhook that old is history: storing it is right, announcing it to the
    # host's automations is not.
    def self.without_callbacks(config)
      config.dup.tap { |quiet| quiet.on_message = quiet.on_comment = quiet.on_postback = nil }
    end
  end
end
