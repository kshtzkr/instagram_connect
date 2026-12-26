require "rails_helper"

# A webhook is acknowledged only after it is stored. These pin what happens to
# that stored delivery: who may run it, when it is deleted, when it is not.
RSpec.describe InstagramConnect::WebhookReceipt do
  let!(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "t")
  end

  def payload(mid: "m1", text: "hello")
    { "object" => "instagram", "entry" => [ {
      "id" => "IGACC",
      "messaging" => [ { "sender" => { "id" => "CUST" }, "recipient" => { "id" => "IGACC" },
                         "message" => { "mid" => mid, "text" => text } } ]
    } ] }
  end

  def receipt(received_at: Time.current, **attrs)
    described_class.create!(payload: payload.to_json, received_at: received_at, **attrs)
  end

  describe "#claim!" do
    it "lets exactly one runner take a receipt" do
      row = receipt
      rival = described_class.find(row.id)

      expect(row.claim!).to be(true)
      expect(rival.claim!).to be(false)
      expect(row.reload.attempts).to eq(1)
    end

    it "lets another runner take a claim whose lease has run out" do
      row = receipt(claimed_at: 16.minutes.ago, attempts: 1)

      expect(row.claim!).to be(true)
      expect(row.reload.attempts).to eq(2)
    end

    it "refuses a claim still inside its lease" do
      expect(receipt(claimed_at: 14.minutes.ago, attempts: 1).claim!).to be(false)
    end
  end

  describe "#ingest!" do
    it "banks the events and removes the receipt" do
      row = receipt

      expect { row.ingest! }.to change(InstagramConnect::Message, :count).by(1)
      expect(described_class.exists?(row.id)).to be(false)
    end

    it "keeps the receipt, released and annotated, when ingest fails" do
      row = receipt.tap(&:claim!)
      allow(InstagramConnect::Ingest).to receive(:call).and_raise(ActiveRecord::ConnectionNotEstablished, "db down")

      expect { row.ingest! }.to raise_error(ActiveRecord::ConnectionNotEstablished)

      row.reload
      expect(row.claimed_at).to be_nil
      expect(row.last_error).to eq("ActiveRecord::ConnectionNotEstablished")
      expect(row.attempts).to eq(1)
    end

    it "records the error's class, never its message" do
      row = receipt.tap(&:claim!)
      allow(InstagramConnect::Ingest).to receive(:call).and_raise(StandardError, "customer said: hello")

      expect { row.ingest! }.to raise_error(StandardError)
      expect(row.reload.last_error).to eq("StandardError")
    end
  end

  describe "scopes" do
    it "calls a receipt overdue once it has waited five minutes unclaimed" do
      fresh = receipt(received_at: 4.minutes.ago)
      waiting = receipt(received_at: 6.minutes.ago)

      expect(described_class.overdue).to contain_exactly(waiting)
      expect(described_class.overdue).not_to include(fresh)
    end

    it "calls a receipt overdue when the runner holding it died" do
      held = receipt(claimed_at: 1.minute.ago, attempts: 1)
      abandoned = receipt(claimed_at: 16.minutes.ago, attempts: 1)

      expect(described_class.overdue).to contain_exactly(abandoned)
      expect(described_class.overdue).not_to include(held)
    end

    it "calls a receipt dead after five failed attempts, and stops retrying it" do
      dead = receipt(received_at: 1.hour.ago, attempts: 5)
      trying = receipt(received_at: 1.hour.ago, attempts: 5, claimed_at: 1.minute.ago)

      expect(described_class.dead).to contain_exactly(dead)
      expect(described_class.overdue).to be_empty
      expect(described_class.dead).not_to include(trying)
    end
  end

  describe ".recover" do
    it "runs an overdue receipt through ingest and deletes it" do
      receipt(received_at: 10.minutes.ago)

      expect { described_class.recover }.to change(InstagramConnect::Message, :count).by(1)
      expect(described_class.count).to eq(0)
    end

    it "leaves a receipt whose job is still within its five minutes" do
      receipt(received_at: 1.minute.ago)

      expect { described_class.recover }.not_to change(InstagramConnect::Message, :count)
      expect(described_class.count).to eq(1)
    end

    it "skips a receipt another runner claimed between the query and the claim" do
      row = receipt(received_at: 10.minutes.ago)
      # The rival wins the race after this run has already read the row.
      allow_any_instance_of(described_class).to receive(:claim!).and_wrap_original do |original|
        described_class.where(id: row.id).update_all(claimed_at: Time.current)
        original.call
      end

      expect { described_class.recover }.not_to change(InstagramConnect::Message, :count)
      expect(described_class.exists?(row.id)).to be(true)
    end

    it "does not duplicate events an earlier attempt already banked" do
      InstagramConnect::Ingest.call(payload: payload)
      receipt(received_at: 10.minutes.ago)

      expect { described_class.recover }.not_to change(InstagramConnect::Message, :count)
      expect(described_class.count).to eq(0)
    end

    it "keeps going past a receipt that fails, and logs its id and class only" do
      log = StringIO.new
      InstagramConnect.configuration.logger = Logger.new(log)
      broken = described_class.create!(payload: "not json", received_at: 10.minutes.ago)
      receipt(received_at: 9.minutes.ago)

      expect { described_class.recover }.to change(InstagramConnect::Message, :count).by(1)

      expect(described_class.pluck(:id)).to eq([ broken.id ])
      expect(log.string).to include("receipt=#{broken.id} recovery failed: JSON::ParserError")
      expect(log.string).not_to include("not json")
    end

    it "survives a failure when the host configured no logger" do
      InstagramConnect.configuration.logger = nil
      described_class.create!(payload: "not json", received_at: 10.minutes.ago)

      expect { described_class.recover }.not_to raise_error
    end

    it "stops retrying after five attempts, and keeps the receipt" do
      row = described_class.create!(payload: "not json", received_at: 10.minutes.ago)

      6.times { described_class.recover }

      expect(row.reload.attempts).to eq(5)
      expect(described_class.dead).to contain_exactly(row)
    end

    it "retries a dead receipt once it is requeued" do
      row = receipt(received_at: 1.hour.ago, attempts: 5, last_error: "StandardError")

      row.requeue!

      expect { described_class.recover }.to change(InstagramConnect::Message, :count).by(1)
    end

    it "fires host callbacks for a recovered delivery" do
      seen = []
      InstagramConnect.configuration.on_message = ->(message) { seen << message.ig_message_id }
      receipt(received_at: 10.minutes.ago)

      described_class.recover

      expect(seen).to eq([ "m1" ])
    end

    it "stores but does not announce a delivery more than a day old" do
      seen = []
      InstagramConnect.configuration.on_message = ->(message) { seen << message.ig_message_id }
      receipt(received_at: 25.hours.ago)

      expect { described_class.recover }.to change(InstagramConnect::Message, :count).by(1)
      expect(seen).to be_empty
      expect(InstagramConnect.configuration.on_message).to be_present
    end

    it "purges a dead receipt once it is older than the retention" do
      old = receipt(received_at: 31.days.ago, attempts: 5)
      kept = receipt(received_at: 29.days.ago, attempts: 5)

      described_class.recover

      expect(described_class.pluck(:id)).to eq([ kept.id ])
      expect(described_class.exists?(old.id)).to be(false)
    end

    it "never purges a receipt that was not attempted, however long it waited" do
      waiting = receipt(received_at: 45.days.ago)

      expect { described_class.recover }.to change(InstagramConnect::Message, :count).by(1)
      expect(described_class.exists?(waiting.id)).to be(false)
    end

    it "does not purge an old receipt a runner is still holding" do
      held = receipt(received_at: 45.days.ago, attempts: 5, claimed_at: 1.minute.ago)

      described_class.recover

      expect(described_class.exists?(held.id)).to be(true)
    end

    it "keeps everything when retention is nil" do
      InstagramConnect.configuration.webhook_receipt_retention = nil
      old = receipt(received_at: 400.days.ago, attempts: 5)

      described_class.recover

      expect(described_class.exists?(old.id)).to be(true)
    end
  end

  it "keeps the payload out of inspect" do
    expect(receipt.inspect).not_to include("hello")
  end

  describe "InstagramConnect.recovery_status" do
    it "counts what is waiting on the recovery jobs" do
      receipt(received_at: 10.minutes.ago)
      oldest = receipt(received_at: 20.minutes.ago)
      receipt(received_at: 1.hour.ago, attempts: 5)
      InstagramConnect::WebhookEvent.claim(field: "messages", dedupe_key: "x", event_type: "messages", payload: {})
                                    .mark_failed!(StandardError.new("no"))

      status = InstagramConnect.recovery_status

      expect(status).to include(overdue_receipts: 2, dead_receipts: 1, failed_events: 1)
      expect(status[:oldest_overdue_receipt_at]).to be_within(1.second).of(oldest.received_at)
    end
  end
end
