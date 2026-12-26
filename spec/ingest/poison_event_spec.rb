require "rails_helper"

# One event the ledger cannot store must not cost the events behind it. Meta
# batches several per delivery and re-sends none of them.
RSpec.describe InstagramConnect::Ingest::Dispatcher, "an event that cannot be banked" do
  let!(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "t")
  end

  let(:payload) do
    { "object" => "instagram", "entry" => [ {
      "id" => "IGACC", "time" => 1_753_600_000,
      "changes" => [
        { "value" => { "id" => "lost" } },
        { "field" => "comments", "value" => { "id" => "c_1", "text" => "hi", "media" => { "id" => "m_1" } } }
      ]
    } ] }
  end

  def ingest
    InstagramConnect::Ingest.call(payload: payload)
  end

  it "still banks and processes the events after it" do
    expect { ingest }.to raise_error(ActiveRecord::RecordInvalid)

    expect(InstagramConnect::Comment.pluck(:comment_id)).to eq([ "c_1" ])
    expect(InstagramConnect::WebhookEvent.where(field: "comments", status: "processed").count).to eq(1)
  end

  it "still raises, so the delivery is not treated as fully ingested" do
    expect { ingest }.to raise_error(ActiveRecord::RecordInvalid)
  end

  it "keeps the stored delivery when one of its events could not be banked" do
    receipt = InstagramConnect::WebhookReceipt.create!(payload: payload.to_json, received_at: Time.current)
    receipt.claim!

    expect { receipt.ingest! }.to raise_error(ActiveRecord::RecordInvalid)

    expect(InstagramConnect::WebhookReceipt.exists?(receipt.id)).to be(true)
    expect(receipt.reload.last_error).to eq("ActiveRecord::RecordInvalid")
    expect(InstagramConnect::Comment.count).to eq(1)
  end

  it "reports the first failure when several events cannot be banked" do
    payload["entry"].first["changes"] << { "value" => { "id" => "also lost" } }

    expect { ingest }.to raise_error(ActiveRecord::RecordInvalid)
    expect(InstagramConnect::Comment.count).to eq(1)
  end
end
