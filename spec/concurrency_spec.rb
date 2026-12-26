require "rails_helper"

# Every claim in the gem is one conditional UPDATE or one unique index, so that
# two workers reaching for the same row cannot both have it. A sequential spec
# cannot show that; these run real threads on separate database connections.
#
# Postgres only: an in-memory SQLite database is private to one connection, so
# a second thread would see an empty schema. The branches these touch are all
# covered by sequential examples elsewhere, which is what the coverage gate on
# the SQLite run relies on.
RSpec.describe "concurrent workers" do
  THREADS = 4

  before do
    skip "needs a database shared between connections" unless ENV["INSTAGRAM_CONNECT_TEST_DATABASE_URL"]
    # Autoload everything the threads will touch before they start.
    [ InstagramConnect::SendMessageJob, InstagramConnect::IngestJob, InstagramConnect::ReplayEventsJob,
      InstagramConnect::StaleSendsJob, InstagramConnect::WebhookReceipt, InstagramConnect::MessageSend,
      InstagramConnect::Comment, InstagramConnect::MediaItem, InstagramConnect::InboundMessage,
      InstagramConnect::Ingest::Dispatcher ].each(&:name)
  end

  let!(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "TOKEN")
  end
  let!(:conversation) do
    InstagramConnect::Conversation.locate(account: account, igsid: "CUST").tap do |thread|
      thread.update!(last_inbound_at: 1.hour.ago, profile_synced_at: Time.current)
    end
  end

  # Starts every thread on the same signal, each on its own connection, and
  # returns what each block returned. An exception in any thread fails the spec.
  def race(count = THREADS)
    gate = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        gate.pop
        ActiveRecord::Base.connection_pool.with_connection { yield(index) }
      end
    end
    count.times { gate << :go }
    threads.map(&:value)
  end

  def dm(mid)
    { "object" => "instagram", "entry" => [ {
      "id" => "IGACC",
      "messaging" => [ { "sender" => { "id" => "CUST" }, "recipient" => { "id" => "IGACC" },
                         "message" => { "mid" => mid, "text" => "hello" } } ]
    } ] }
  end

  def count_callbacks
    seen = Queue.new
    InstagramConnect.configuration.on_message = ->(message) { seen << message.ig_message_id }
    InstagramConnect.configuration.on_comment = ->(comment) { seen << comment.comment_id }
    seen
  end

  it "sends a message once when several workers pick up the same job" do
    message = conversation.messages.create!(direction: "outbound", status: "pending", kind: "dm",
                                            source: "manual", body: "hello")
    send = stub_request(:post, "https://graph.instagram.com/v21.0/me/messages")
           .to_return(status: 200, body: { message_id: "mid-1" }.to_json)

    race { InstagramConnect::SendMessageJob.perform_now(message.id) }

    expect(send).to have_been_requested.once
    expect(message.reload.status).to eq("sent")
    expect(message.sends.count).to eq(1)
  end

  it "gives a receipt to exactly one of several claimants" do
    receipt = InstagramConnect::WebhookReceipt.create!(payload: dm("m1").to_json, received_at: Time.current)

    won = race(8) { InstagramConnect::WebhookReceipt.find(receipt.id).claim! }

    expect(won.count(true)).to eq(1)
    expect(receipt.reload.attempts).to eq(1)
  end

  it "ingests a delivery once when its job and several recovery runs race for it" do
    callbacks = count_callbacks
    receipt = InstagramConnect::WebhookReceipt.create!(payload: dm("m2").to_json, received_at: 10.minutes.ago)

    race do |index|
      if index.zero?
        InstagramConnect::IngestJob.perform_now("receipt_id" => receipt.id)
      else
        InstagramConnect::WebhookReceipt.recover
      end
    end

    expect(InstagramConnect::Message.where(ig_message_id: "m2").count).to eq(1)
    expect(InstagramConnect::WebhookReceipt.count).to eq(0)
    expect(callbacks.size).to eq(1)
  end

  it "stores one row when Meta delivers the same webhook several times at once" do
    callbacks = count_callbacks

    race { InstagramConnect::Ingest.call(payload: dm("m3")) }

    expect(InstagramConnect::Message.where(ig_message_id: "m3").count).to eq(1)
    expect(InstagramConnect::WebhookEvent.where(dedupe_key: "m3").count).to eq(1)
    expect(conversation.reload.unread_count).to eq(1)
    expect(callbacks.size).to eq(1)
  end

  it "replays an event once when several replay runs overlap" do
    callbacks = count_callbacks
    event = InstagramConnect::WebhookEvent.claim(
      field: "messages", dedupe_key: "m4", event_type: "messages", account: account, entry_id: "IGACC",
      payload: dm("m4")["entry"].first["messaging"].first
    )
    event.mark_failed!(StandardError.new("earlier bug"))

    race { InstagramConnect::ReplayEventsJob.perform_now }

    expect(InstagramConnect::Message.where(ig_message_id: "m4").count).to eq(1)
    expect(event.reload.status).to eq("processed")
    expect(event.attempts).to eq(1)
    expect(callbacks.size).to eq(1)
  end

  it "keeps one comment row when the same comment is upserted from several workers" do
    rows = race do
      InstagramConnect::Comment.record(account: account, comment_id: "c_1", media_id: "m_1",
                                       text: "LADAKH", from_username: "fan")
    end

    expect(InstagramConnect::Comment.where(comment_id: "c_1").count).to eq(1)
    expect(rows.map(&:id).uniq.size).to eq(1)
  end

  it "confirms a send from one echo only when the same echo is ingested several times at once" do
    message = conversation.messages.create!(direction: "outbound", status: "pending", kind: "dm",
                                            source: "manual", body: "hello")
    stub_request(:post, "https://graph.instagram.com/v21.0/me/messages").to_raise(Net::ReadTimeout)
    InstagramConnect::SendMessageJob.perform_now(message.id)
    echo = dm("mid-echo")
    echo["entry"].first["messaging"].first.merge!(
      "sender" => { "id" => "IGACC" }, "recipient" => { "id" => "CUST" },
      "timestamp" => (Time.current.to_f * 1000).to_i,
      "message" => { "mid" => "mid-echo", "is_echo" => true, "text" => "hello" }
    )

    race { InstagramConnect::Ingest.call(payload: echo) }

    expect(conversation.messages.count).to eq(1)
    expect(message.reload.status).to eq("sent")
    expect(message.sends.where(ig_message_id: "mid-echo").count).to eq(1)
  end

  it "marks an abandoned message stalled once when several recovery runs overlap" do
    message = conversation.messages.create!(direction: "outbound", status: "sending", kind: "dm",
                                            source: "manual", body: "hello")
    message.update_columns(updated_at: 11.minutes.ago)
    refreshed = Queue.new
    allow_any_instance_of(InstagramConnect::Message).to receive(:broadcast_refresh) { refreshed << 1 }

    race { InstagramConnect::StaleSendsJob.perform_now }

    expect(message.reload.failure_reason).to eq("stalled")
    expect(refreshed.size).to eq(1)
  end
end
