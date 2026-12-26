require "rails_helper"

# Two connected accounts can see the same Meta id: one comments on the other's
# post, or they message each other. The unique indexes are per account, so the
# lookups have to be too — a global lookup hands one account's row to the other.
RSpec.describe "account-scoped lookups" do
  let!(:first) do
    InstagramConnect::Account.create!(ig_user_id: "IG_A", auth_path: "instagram_login", access_token: "t")
  end
  let!(:second) do
    InstagramConnect::Account.create!(ig_user_id: "IG_B", auth_path: "instagram_login", access_token: "t")
  end

  describe InstagramConnect::Comment, ".record" do
    def record(account, text)
      described_class.record(account: account, comment_id: "c_1", media_id: "m_1",
                             text: text, from_username: "fan")
    end

    it "keeps one row per account for a comment both accounts can see" do
      mine = record(first, "seen by A")
      theirs = record(second, "seen by B")

      expect(theirs.id).not_to eq(mine.id)
      expect(mine.reload.account_id).to eq(first.id)
      expect(mine.text).to eq("seen by A")
    end

    it "still upserts within one account" do
      record(first, "old")
      record(first, "edited")

      expect(described_class.where(account_id: first.id).pluck(:text)).to eq([ "edited" ])
    end

    it "returns the row a concurrent writer inserted first" do
      winner = record(first, "winner")
      allow(described_class).to receive(:find_or_initialize_by).and_wrap_original do |original, *args|
        allow(described_class).to receive(:find_or_initialize_by).and_call_original
        described_class.new(account_id: first.id, comment_id: "c_1")
      end

      expect(record(first, "loser").id).to eq(winner.id)
      expect(described_class.count).to eq(1)
    end

    it "still raises for a comment that is invalid on its own" do
      expect {
        described_class.record(account: first, comment_id: "", media_id: "m", text: "x", from_username: "a")
      }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end

  describe InstagramConnect::Ingest::Handlers::MessageReactions do
    def message_for(account, igsid)
      conversation = InstagramConnect::Conversation.locate(account: account, igsid: igsid)
      InstagramConnect::Message.create!(conversation: conversation, direction: "inbound",
                                        status: "received", kind: "dm", ig_message_id: "shared-mid")
    end

    it "attaches a reaction to this account's message, not another account's with the same id" do
      message_for(first, "CUST_A")
      mine = message_for(second, "CUST_B")
      event = { "sender" => { "id" => "CUST_B" }, "timestamp" => 1_753_600_000_000,
                "reaction" => { "mid" => "shared-mid", "action" => "react", "reaction" => "love" } }
      envelope = InstagramConnect::Ingest::Envelope.new(
        account: second, field: "message_reactions", event: event, object: "instagram",
        entry_id: "IG_B", occurred_at: Time.zone.at(1_753_600_000),
        config: InstagramConnect.configuration
      )

      reaction = described_class.new(envelope).call

      expect(reaction.message_id).to eq(mine.id)
      expect(reaction.conversation.account_id).to eq(second.id)
    end
  end
end
