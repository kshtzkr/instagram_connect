module InstagramConnect
  # One message bubble in a DM thread (or a story reply mirrored as a DM).
  class Message < ApplicationRecord
    self.table_name = "instagram_connect_messages"

    DIRECTIONS = %w[inbound outbound].freeze
    STATUSES = %w[received pending sending sent failed].freeze
    KINDS = %w[dm story_reply story_mention reaction postback share unsupported].freeze
    SOURCES = %w[inbound manual api operator_app].freeze
    MEDIA_STATUSES = %w[none pending downloadable attached unavailable].freeze
    PREVIEW_LIMIT = 140
    # A send that has made no progress for this long has lost its worker.
    STALE_SEND_AFTER = 10 * 60

    belongs_to :conversation, class_name: "InstagramConnect::Conversation"
    # Denormalized from the conversation so account-scoped queries and stream
    # names do not need a join, and so uniqueness can be scoped per account.
    before_validation :inherit_account_id

    has_many :attachments, -> { order(:position) },
             class_name: "InstagramConnect::MessageAttachment",
             foreign_key: :message_id, dependent: :destroy
    has_many :reactions, class_name: "InstagramConnect::MessageReaction",
             foreign_key: :message_id, dependent: :nullify
    has_many :sends, class_name: "InstagramConnect::MessageSend",
             foreign_key: :message_id, dependent: :delete_all

    validates :direction, inclusion: { in: DIRECTIONS }
    validates :status, inclusion: { in: STATUSES }
    validates :kind, inclusion: { in: KINDS }

    scope :inbound, -> { where(direction: "inbound") }
    scope :outbound, -> { where(direction: "outbound") }
    # Claimed by a worker that then stopped. See StaleSendsJob.
    scope :stale_sending, -> { where(status: "sending", updated_at: ...(Time.current - STALE_SEND_AFTER)) }
    # Failed with the outcome unknown: Meta may well have delivered it.
    scope :stalled, -> { where(status: "failed", failure_reason: "stalled") }
    # The states an echo may still settle: a send under way, or one given up on.
    scope :awaiting_proof, -> { where(status: "sending").or(stalled) }
    # Ordered by Meta's clock, falling back to ours for rows written before
    # sent_at existed. A webhook batch delayed by a redeploy would otherwise
    # reorder the thread.
    scope :chronological, -> { order(Arel.sql("COALESCE(sent_at, created_at)"), :id) }

    # Extension point: a host rendering this record live overrides it to
    # re-broadcast current state after a callback-free write (update_all, which
    # the send and media paths both use to stay atomic). A no-op here keeps the
    # gem free of any Turbo dependency.
    def broadcast_refresh; end

    def occurred_at
      sent_at || created_at
    end

    # The attachment half of this send is done. Mirrors delivered_parts_count
    # for the text half, so a resumed job never re-sends the photo.
    def attachment_delivered?
      attachment_delivered_at.present?
    end

    def deleted?
      deleted_at.present?
    end

    def text_parts
      TextSplitter.split(body.to_s).reject(&:blank?)
    end

    # The sends this message takes, in order: the attachment, then each part.
    def send_parts
      (attachment_upload_id.present? ? [ MessageSend::ATTACHMENT ] : []) + text_parts.each_index.to_a
    end

    # The first send's Meta id is the message's identity, the one its echo
    # carries back.
    def adopt_meta_id(mid)
      return if ig_message_id.present? || mid.blank?

      update!(ig_message_id: mid)
    rescue ActiveRecord::RecordNotUnique
      # An echo beat the HTTP answer, could not be placed, and holds this id on
      # a bubble of its own. The send rows still carry it.
      restore_attributes([ "ig_message_id" ])
    end

    # Marks the message sent once every one of its sends carries a Meta id —
    # which, for a send whose HTTP answer was lost, only an echo can supply.
    # Conditional on the message still awaiting that proof, so it cannot undo
    # a retry that has just re-queued it. A worker still on the last send
    # simply finds the work done.
    def settle_from_sends!
      mids = sends.confirmed.order(:part).pluck(:part, :ig_message_id).to_h
      parts = send_parts
      return false unless parts.any? && parts.all? { |part| mids.key?(part) }

      now = Time.current
      settled = self.class.awaiting_proof.where(id: id).update_all(
        status: "sent", failure_reason: nil, error_message: nil, updated_at: now,
        delivered_parts_count: text_parts.size,
        attachment_delivered_at: attachment_delivered_at || (now if attachment_upload_id.present?)
      )
      return false unless settled == 1

      reload
      adopt_meta_id(mids.values.first)
      broadcast_refresh
      true
    end

    def inbound?
      direction == "inbound"
    end

    def outbound?
      direction == "outbound"
    end

    # Short summary used for the inbox row preview.
    def preview
      return body.to_s.truncate(PREVIEW_LIMIT) if body.present?
      "[#{kind}]"
    end

    private

    def inherit_account_id
      self.account_id ||= conversation&.account_id
    end
  end
end
