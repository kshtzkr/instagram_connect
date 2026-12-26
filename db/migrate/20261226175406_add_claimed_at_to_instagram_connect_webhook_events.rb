# Lets one runner hold an event while it works on it.
#
# Replay can be started from several processes at once, and the live job may
# still be working on an event when replay reaches it. Counting attempts does
# not keep two runners apart: the second reads the row after the first has
# counted its attempt, and takes it again. A claim with a timestamp does, and
# a claim that is too old to be alive belongs to a worker that died.
class AddClaimedAtToInstagramConnectWebhookEvents < ActiveRecord::Migration[7.1]
  def change
    add_column :instagram_connect_webhook_events, :claimed_at, :datetime, if_not_exists: true
  end
end
