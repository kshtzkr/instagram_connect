module InstagramConnect
  # One row per webhook event Meta delivered, stored verbatim before anything
  # interprets it. See the migration for why this exists rather than a counter.
  class WebhookEvent < ApplicationRecord
    self.table_name = "instagram_connect_webhook_events"

    STATUSES = %w[pending processed unhandled failed].freeze
    # How long a runner may hold an event. A claim older than this belongs to
    # a worker that died, and the event may be taken again.
    LEASE = 15 * 60

    belongs_to :account, class_name: "InstagramConnect::Account", optional: true
    belongs_to :subject, polymorphic: true, optional: true

    validates :field, :event_type, :dedupe_key, presence: true
    validates :status, inclusion: { in: STATUSES }

    scope :pending, -> { where(status: "pending") }
    scope :replayable, -> { where(status: %w[pending unhandled failed]) }
    scope :for_field, ->(field) { where(field: field) }
    scope :chronological, -> { order(:occurred_at, :id) }
    # Not in another runner's hands right now.
    scope :unclaimed, -> { where("claimed_at IS NULL OR claimed_at < ?", Time.current - LEASE) }

    # Claims an event for processing, or returns nil if this exact event was
    # already delivered. Meta retries webhooks it considers unacknowledged, so
    # duplicates are routine rather than exceptional — the unique index on
    # [field, dedupe_key] is what makes the claim atomic under concurrency.
    def self.claim(field:, dedupe_key:, event_type:, payload:, account: nil,
                   object: nil, entry_id: nil, occurred_at: nil, handler: nil)
      create!(
        account: account,
        object: object,
        field: field,
        event_type: event_type,
        dedupe_key: dedupe_key,
        entry_id: entry_id,
        occurred_at: occurred_at,
        received_at: Time.current,
        # Held by the runner that banked it until it marks the outcome.
        claimed_at: Time.current,
        handler: handler,
        payload: payload,
        status: "pending"
      )
    rescue ActiveRecord::RecordNotUnique
      nil
    end

    # A conditional transition. Returns true only to the runner that moved the
    # event out of a non-processed state, so when the live job and a replay
    # finish the same event, exactly one of them goes on to tell the host.
    def mark_processed!(subject = nil)
      now = Time.current
      won = self.class.where(id: id).where.not(status: "processed").update_all(
        status: "processed", processed_at: now, updated_at: now, claimed_at: nil,
        subject_type: subject&.class&.polymorphic_name, subject_id: subject&.id
      ) == 1
      reload
      won
    end

    # Recorded, not dropped: a field the gem does not parse yet is still worth
    # keeping, because replaying it later is the only way to recover events Meta
    # will never send again.
    def mark_unhandled!
      update!(status: "unhandled", processed_at: Time.current, claimed_at: nil)
    end

    # Takes the event for this runner and counts the attempt, or returns false
    # when another runner holds it or it is already processed. One conditional
    # UPDATE, so any number of replay runs can reach for the same row.
    def claim!
      now = Time.current
      self.class.unclaimed.where(id: id).where.not(status: "processed")
          .update_all([ "claimed_at = ?, attempts = attempts + 1", now ]) == 1
    end

    def mark_failed!(error)
      update!(
        status: "failed",
        processed_at: Time.current,
        claimed_at: nil,
        error_class: error.class.name,
        error_message: error.message.to_s.truncate(1000)
      )
    end

    def processed?
      status == "processed"
    end
  end
end
