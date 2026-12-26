module InstagramConnect
  # One call to Meta's Send API for one part of a message. See the migration
  # for why a message needs more than its own row to account for its sends.
  class MessageSend < ApplicationRecord
    self.table_name = "instagram_connect_message_sends"

    ATTACHMENT = -1
    OUTCOMES = %w[sent error not_sent unknown].freeze

    belongs_to :message, class_name: "InstagramConnect::Message"

    # Meta's id is known: its HTTP answer said so, or its echo did.
    scope :confirmed, -> { where.not(ig_message_id: nil) }
    # Meta may have received these without this system learning the id: the
    # answer was lost, or the worker died mid-call. A send Meta refused, or
    # one whose connection was never made, is not among them.
    scope :unresolved, -> { where(ig_message_id: nil, outcome: [ nil, "unknown" ]) }

    def self.open(message, part)
      create!(message_id: message.id, account_id: message.account_id,
              conversation_id: message.conversation_id, part: part, started_at: Time.current)
    end

    def close!(outcome, ig_message_id: nil, error_code: nil)
      assign_attributes(outcome: outcome, error_code: error_code, finished_at: Time.current)
      self.ig_message_id = ig_message_id if ig_message_id.present?
      save!
    rescue ActiveRecord::RecordNotUnique
      # Another send already carries this id. The outcome still stands.
      restore_attributes([ "ig_message_id" ])
      save!
    end

    # Stamps Meta's id from an echo. Conditional, so an echo and the job's own
    # answer cannot both write, and one id never lands on two sends.
    def confirm!(mid)
      self.class.where(id: id, ig_message_id: nil)
          .update_all(ig_message_id: mid, updated_at: Time.current) == 1
    rescue ActiveRecord::RecordNotUnique
      false
    end
  end
end
