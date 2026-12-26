# A verified webhook delivery, stored before it is acknowledged.
#
# The endpoint used to answer 200 once a job was enqueued, with the ledger row
# written later inside that job. A job lost between the two (a queue that
# drops work on restart, a worker killed before its first write) lost the
# event for good, because Meta does not re-deliver what it was told arrived.
# This row is written in the request and removed once its events are banked.
class CreateInstagramConnectWebhookReceipts < ActiveRecord::Migration[7.1]
  def change
    create_table :instagram_connect_webhook_receipts, if_not_exists: true do |t|
      # The raw body exactly as verified. Text rather than JSON so it can be
      # encrypted with Active Record Encryption.
      t.text :payload, null: false
      t.datetime :received_at, null: false
      # Set by the runner that holds this receipt; a claim older than the
      # lease belongs to a worker that died.
      t.datetime :claimed_at
      t.integer :attempts, null: false, default: 0
      # The exception class only. A message could quote the payload.
      t.string :last_error
      t.timestamps
    end

    add_index :instagram_connect_webhook_receipts, :received_at, if_not_exists: true
  end
end
