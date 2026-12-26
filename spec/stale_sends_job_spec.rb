require "rails_helper"

# A worker that dies after claiming a message leaves it "sending" for ever.
# This job is the recovery for that, and it is one a host has to run: nothing
# in the gem schedules it. It settles what Meta's echoes have proved and marks
# the rest for an operator. It never sends.
RSpec.describe InstagramConnect::StaleSendsJob do
  let!(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "TOKEN")
  end
  let!(:conversation) do
    InstagramConnect::Conversation.locate(account: account, igsid: "CUST").tap do |thread|
      thread.update!(last_inbound_at: 1.hour.ago, profile_synced_at: Time.current)
    end
  end

  def abandoned(body: "hello", age: 11.minutes, **attrs)
    message = conversation.messages.create!(direction: "outbound", status: "sending", kind: "dm",
                                            source: "manual", body: body, **attrs)
    message.update_columns(updated_at: age.ago)
    message
  end

  def in_flight(message, part: 0, at: 11.minutes.ago)
    InstagramConnect::MessageSend.create!(message_id: message.id, account_id: account.id,
                                          conversation_id: conversation.id, part: part, started_at: at)
  end

  def echo(mid:, text: nil, at:, attachment: false)
    payload = { "mid" => mid, "is_echo" => true }
    payload["text"] = text if text
    payload["attachments"] = [ { "type" => "image", "payload" => {} } ] if attachment
    InstagramConnect::Ingest.call(payload: { "object" => "instagram", "entry" => [ {
      "id" => "IGACC",
      "messaging" => [ { "sender" => { "id" => "IGACC" }, "recipient" => { "id" => "CUST" },
                         "timestamp" => (at.to_f * 1000).to_i, "message" => payload } ]
    } ] })
  end

  it "marks a message its worker abandoned as stalled, and sends nothing" do
    message = abandoned

    described_class.perform_now

    message.reload
    expect(message.status).to eq("failed")
    expect(message.failure_reason).to eq("stalled")
    expect(message.error_message).to include("may already have received")
    expect(a_request(:any, /graph/)).not_to have_been_made
  end

  it "leaves a message a worker is still sending" do
    message = abandoned(age: 2.minutes)

    described_class.perform_now

    expect(message.reload.status).to eq("sending")
  end

  it "is not needed when the worker died after Meta accepted the message: the echo settles it" do
    message = abandoned
    call = in_flight(message)

    echo(mid: "mid-1", text: "hello", at: call.started_at + 1.second)

    message.reload
    expect(message.status).to eq("sent")
    expect(message.ig_message_id).to eq("mid-1")
    expect(message.delivered_parts_count).to eq(1)
    expect(conversation.messages.count).to eq(1)
  end

  it "lets a later echo settle a message it had already marked stalled" do
    message = abandoned
    call = in_flight(message)
    described_class.perform_now
    expect(message.reload.failure_reason).to eq("stalled")

    echo(mid: "mid-1", text: "hello", at: call.started_at + 1.second)

    expect(message.reload.status).to eq("sent")
  end

  it "marks stalled a message whose worker died before any call was made" do
    message = abandoned

    described_class.perform_now

    expect(message.sends).to be_empty
    expect(message.reload.failure_reason).to eq("stalled")
  end

  it "sees an attachment-only message settled by its echo" do
    message = abandoned(body: nil, attachment_upload_id: "att-1")
    call = in_flight(message, part: InstagramConnect::MessageSend::ATTACHMENT)

    echo(mid: "mid-photo", attachment: true, at: call.started_at + 1.second)

    message.reload
    expect(message.status).to eq("sent")
    expect(message.attachment_delivered_at).to be_present
    expect(message.ig_message_id).to eq("mid-photo")
  end

  it "still marks stalled a message only some of whose sends an echo confirmed" do
    message = abandoned(body: "caption", attachment_upload_id: "att-1")
    call = in_flight(message, part: InstagramConnect::MessageSend::ATTACHMENT)
    echo(mid: "mid-photo", attachment: true, at: call.started_at + 1.second)
    message.update_columns(updated_at: 11.minutes.ago)

    described_class.perform_now

    expect(message.reload.failure_reason).to eq("stalled")
  end

  it "never settles a message that has nothing to send" do
    message = abandoned(body: nil)

    described_class.perform_now

    expect(message.reload.failure_reason).to eq("stalled")
  end

  it "tells the host to re-render what it changed" do
    abandoned
    refreshed = 0
    allow_any_instance_of(InstagramConnect::Message).to receive(:broadcast_refresh) { refreshed += 1 }

    described_class.perform_now

    expect(refreshed).to eq(1)
  end

  it "changes nothing on a second run, or when another process got there first" do
    message = abandoned
    calls = 0
    # The second lookup is the conditional write: by then a retry has re-queued it.
    allow(InstagramConnect::Message).to receive(:stale_sending).and_wrap_original do |original|
      InstagramConnect::Message.where(id: message.id).update_all(status: "pending") if (calls += 1) == 2
      original.call
    end

    described_class.perform_now
    described_class.perform_now

    expect(message.reload.status).to eq("pending")
    expect(message.failure_reason).to be_nil
  end

  it "is counted in recovery_status until it runs" do
    abandoned

    expect(InstagramConnect.recovery_status[:stale_sends]).to eq(1)
    described_class.perform_now
    expect(InstagramConnect.recovery_status[:stale_sends]).to eq(0)
  end

  it "is not scheduled by the gem" do
    recurring = Dir[File.expand_path("../{config,lib}/**/*.{yml,yaml}", __dir__)]

    expect(recurring.grep(/recurring|schedule|cron/)).to be_empty
  end
end
