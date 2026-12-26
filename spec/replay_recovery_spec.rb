require "rails_helper"

# Replay is the recovery path for events that failed, or that were stored but
# never processed. These pin three things it got wrong: it never told the host,
# rows that could never progress blocked the ones that could, and it could run
# an event the live job was still in the middle of.
RSpec.describe InstagramConnect::ReplayEventsJob, "recovery" do
  let!(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "t")
  end

  def bank(field:, key:, payload:, status: "failed", occurred_at: nil, account_record: account)
    event = InstagramConnect::WebhookEvent.claim(
      field: field, dedupe_key: key, event_type: field, payload: payload,
      account: account_record, entry_id: "IGACC", occurred_at: occurred_at
    )
    event.mark_failed!(StandardError.new("earlier bug")) if status == "failed"
    event.mark_unhandled! if status == "unhandled"
    event
  end

  def dm(mid)
    { "sender" => { "id" => "CUST" }, "recipient" => { "id" => "IGACC" },
      "message" => { "mid" => mid, "text" => "hello" } }
  end

  def comment(id)
    { "field" => "comments", "value" => { "id" => id, "text" => "LADAKH", "media" => { "id" => "m_1" } } }
  end

  let(:messages) { [] }
  let(:comments) { [] }

  before do
    InstagramConnect.configuration.on_message = ->(message) { messages << message.ig_message_id }
    InstagramConnect.configuration.on_comment = ->(record) { comments << record.comment_id }
  end

  describe "host callbacks" do
    it "tells the host about a message that only succeeded on replay" do
      bank(field: "messages", key: "m1", payload: dm("m1"))

      described_class.perform_now

      expect(messages).to eq([ "m1" ])
    end

    it "tells the host about a recovered comment" do
      bank(field: "comments", key: "c1", payload: comment("c1"))

      described_class.perform_now

      expect(comments).to eq([ "c1" ])
    end

    it "tells the host about a recovered postback, which has no row of its own" do
      taps = []
      InstagramConnect.configuration.on_postback = ->(tap) { taps << tap[:payload] }
      bank(field: "messaging_postbacks", key: "p1",
           payload: { "sender" => { "id" => "CUST" }, "postback" => { "mid" => "p1", "payload" => "START" } })

      described_class.perform_now

      expect(taps).to eq([ "START" ])
    end

    it "stays silent about an event more than a day old" do
      bank(field: "messages", key: "old", payload: dm("old"), occurred_at: 25.hours.ago)

      expect { described_class.perform_now }.to change(InstagramConnect::Message, :count).by(1)
      expect(messages).to be_empty
    end

    it "judges age by when the event was received when Meta sent no clock" do
      event = bank(field: "messages", key: "noclock", payload: dm("noclock"))
      event.update_columns(received_at: 25.hours.ago)

      described_class.perform_now

      expect(messages).to be_empty
    end

    it "stays silent about a comment a sync already imported and announced" do
      InstagramConnect::Comment.record(account: account, comment_id: "c2", media_id: "m_1",
                                       text: "LADAKH", from_username: "fan")
      bank(field: "comments", key: "c2", payload: comment("c2"))

      described_class.perform_now

      expect(comments).to be_empty
      expect(InstagramConnect::WebhookEvent.find_by(dedupe_key: "c2").status).to eq("processed")
    end

    it "stays silent about a message an earlier attempt had already stored" do
      conversation = InstagramConnect::Conversation.locate(account: account, igsid: "CUST")
      InstagramConnect::Message.create!(conversation: conversation, direction: "inbound", status: "received",
                                        kind: "dm", ig_message_id: "m3", body: "hello")
      bank(field: "messages", key: "m3", payload: dm("m3"))

      described_class.perform_now

      expect(messages).to be_empty
    end

    it "does not fail the event when the host's callback raises" do
      InstagramConnect.configuration.on_message = ->(_message) { raise "host exploded" }
      event = bank(field: "messages", key: "m4", payload: dm("m4"))

      expect { described_class.perform_now }.not_to raise_error
      expect(event.reload.status).to eq("processed")
    end

    it "does not need a logger to survive a raising callback" do
      InstagramConnect.configuration.on_message = ->(_message) { raise "host exploded" }
      InstagramConnect.configuration.logger = nil
      bank(field: "messages", key: "m5", payload: dm("m5"))

      expect { described_class.perform_now }.not_to raise_error
    end

    it "ignores a callback that is not callable" do
      InstagramConnect.configuration.on_message = "not a proc"
      event = bank(field: "messages", key: "m6", payload: dm("m6"))

      described_class.perform_now

      expect(event.reload.status).to eq("processed")
    end
  end

  describe "the fence between two runners" do
    it "lets only one of two replay runs take an event" do
      event = bank(field: "messages", key: "m7", payload: dm("m7"))
      stale_copy = InstagramConnect::WebhookEvent.find(event.id)
      job = described_class.new

      job.send(:replay, event, InstagramConnect.configuration)
      job.send(:replay, stale_copy, InstagramConnect.configuration)

      expect(messages).to eq([ "m7" ])
      expect(event.reload.attempts).to eq(1)
    end

    it "fires nothing on replay when the live job finished the event first" do
      event = bank(field: "comments", key: "c8", payload: comment("c8"))
      allow(InstagramConnect::MediaItem).to receive(:record).and_wrap_original do |original, **args|
        InstagramConnect::WebhookEvent.where(id: event.id).update_all(status: "processed")
        original.call(**args)
      end

      described_class.perform_now

      expect(comments).to be_empty
    end

    it "fires nothing on the live path when a replay finished the event first" do
      allow(InstagramConnect::MediaItem).to receive(:record).and_wrap_original do |original, **args|
        InstagramConnect::WebhookEvent.update_all(status: "processed")
        original.call(**args)
      end

      InstagramConnect::Ingest.call(
        payload: { "object" => "instagram", "entry" => [ { "id" => "IGACC", "changes" => [ comment("c9") ] } ] }
      )

      expect(comments).to be_empty
      expect(InstagramConnect::Comment.exists?(comment_id: "c9")).to be(true)
    end

    it "reports who won the transition" do
      event = bank(field: "messages", key: "m10", payload: dm("m10"))

      expect(event.mark_processed!).to be(true)
      expect(event.mark_processed!).to be(false)
    end
  end

  describe "which rows it takes" do
    it "is not blocked by rows nothing can process" do
      bank(field: "response_feedback", key: "f1", payload: { "feedback" => "x" }, status: "unhandled")
      bank(field: "messages", key: "orphan", payload: dm("orphan"), status: "unhandled", account_record: nil)
      wanted = bank(field: "messages", key: "m11", payload: dm("m11"))

      described_class.perform_now(limit: 1)

      expect(wanted.reload.status).to eq("processed")
    end

    it "takes the least-attempted rows first, so a poison row cannot starve the rest" do
      poison = bank(field: "messages", key: "poison", payload: dm("poison"))
      poison.update_columns(attempts: 7)
      fresh = bank(field: "messages", key: "m12", payload: dm("m12"))

      described_class.perform_now(limit: 1)

      expect(fresh.reload.status).to eq("processed")
      expect(poison.reload.status).to eq("failed")
    end

    it "leaves an event whose account row is gone" do
      event = bank(field: "messages", key: "m13", payload: dm("m13"))
      event.update_columns(account_id: 0)

      described_class.perform_now

      expect(event.reload.status).to eq("failed")
      expect(event.attempts).to eq(0)
    end

    it "leaves a pending event the live job may still be running" do
      event = bank(field: "messages", key: "m14", payload: dm("m14"), status: "pending")

      described_class.perform_now

      expect(event.reload.status).to eq("pending")
      expect(messages).to be_empty
    end

    it "takes a pending event whose runner died, once its claim is fifteen minutes old" do
      event = bank(field: "messages", key: "m15", payload: dm("m15"), status: "pending")
      event.update_columns(claimed_at: 16.minutes.ago)

      described_class.perform_now

      expect(event.reload.status).to eq("processed")
      expect(event.claimed_at).to be_nil
      expect(messages).to eq([ "m15" ])
    end

    it "leaves alone for five minutes a pending event a version before 0.4 banked, which carries no claim" do
      event = bank(field: "messages", key: "m16", payload: dm("m16"), status: "pending")
      event.update_columns(claimed_at: nil)

      described_class.perform_now
      expect(event.reload.status).to eq("pending")

      event.update_columns(received_at: 6.minutes.ago)
      described_class.perform_now
      expect(event.reload.status).to eq("processed")
    end
  end

  describe "the claim on an event" do
    def claimed(**attrs)
      bank(field: "messages", key: SecureRandom.hex(4), payload: dm("x"), status: "pending").tap do |event|
        event.update_columns(**attrs) if attrs.any?
      end
    end

    it "is held from the moment the event is banked" do
      expect(claimed.claimed_at).to be_within(5.seconds).of(Time.current)
    end

    it "is refused while another runner holds it" do
      expect(claimed.claim!).to be(false)
    end

    it "is given once the holder's lease has run out, and counts the attempt" do
      event = claimed(claimed_at: 16.minutes.ago)

      expect(event.claim!).to be(true)
      expect(event.reload.attempts).to eq(1)
    end

    it "is given to exactly one of two runners" do
      event = claimed(claimed_at: nil)
      rival = InstagramConnect::WebhookEvent.find(event.id)

      expect(event.claim!).to be(true)
      expect(rival.claim!).to be(false)
    end

    it "is never given for an event that is already processed" do
      event = claimed(claimed_at: nil)
      event.mark_processed!

      expect(event.claim!).to be(false)
    end

    it "is released when the event is processed, fails, or turns out unhandled" do
      expect(claimed.tap(&:mark_processed!).claimed_at).to be_nil
      expect(claimed.tap { |e| e.mark_failed!(StandardError.new("no")) }.claimed_at).to be_nil
      expect(claimed.tap(&:mark_unhandled!).claimed_at).to be_nil
    end
  end
end
