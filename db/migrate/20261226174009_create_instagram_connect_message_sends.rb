# One row per call to Meta's Send API.
#
# A message can take several sends (a photo, then its caption; a long reply
# split into parts), and each one gets its own Meta id and its own echo. The
# message row kept only the first id, so the echoes of the rest matched
# nothing and appeared as extra bubbles. And when the HTTP answer to a send is
# lost, this row — written before the call — is what a later echo is matched
# against to learn that the customer did receive it.
#
# No message text is stored here.
class CreateInstagramConnectMessageSends < ActiveRecord::Migration[7.1]
  def change
    create_table :instagram_connect_message_sends, if_not_exists: true do |t|
      t.bigint :message_id, null: false
      t.bigint :account_id, null: false
      t.bigint :conversation_id, null: false
      # The text part's index, or -1 for the attachment.
      t.integer :part, null: false
      t.datetime :started_at, null: false
      t.datetime :finished_at
      # sent, error, not_sent, unknown — or NULL while the call is in flight,
      # which is also what a worker killed mid-call leaves behind.
      t.string :outcome
      t.string :error_code
      t.string :ig_message_id
      t.timestamps
    end

    add_index :instagram_connect_message_sends, [ :account_id, :ig_message_id ],
              unique: true, name: "index_instagram_connect_sends_on_account_and_mid", if_not_exists: true
    add_index :instagram_connect_message_sends, [ :conversation_id, :started_at ],
              name: "index_instagram_connect_sends_on_conversation_and_time", if_not_exists: true
    add_index :instagram_connect_message_sends, :message_id, if_not_exists: true
  end
end
