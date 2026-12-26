module InstagramConnect
  # A comment on one of the account's media objects. Upserted from the
  # `comments` webhook; moderation state (hidden/replied) is tracked here.
  class Comment < ApplicationRecord
    self.table_name = "instagram_connect_comments"

    belongs_to :account, class_name: "InstagramConnect::Account"

    validates :comment_id, presence: true, uniqueness: { scope: :account_id }

    scope :visible, -> { where(hidden_at: nil) }

    # Upsert by Meta comment id — the same comment can arrive more than once.
    # Scoped to the account, as the unique index is: two connected accounts can
    # both see one comment, and each keeps its own row.
    def self.record(account:, comment_id:, media_id:, text:, from_username:, parent_id: nil)
      retried = false
      begin
        comment = find_or_initialize_by(account_id: account.id, comment_id: comment_id)
        comment.assign_attributes(media_id: media_id, text: text, from_username: from_username, parent_id: parent_id)
        comment.save!
        comment
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
        # A concurrent writer inserted it first; the second pass finds that row.
        raise if retried

        retried = true
        retry
      end
    end

    def hidden?
      hidden_at.present?
    end
  end
end
