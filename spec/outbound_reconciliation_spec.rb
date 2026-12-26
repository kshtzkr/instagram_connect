require "rails_helper"

# Meta answers a send over HTTP, and separately echoes every message the
# account sends back over the webhook. When the HTTP answer is lost the echo is
# the only proof the customer received anything — and when it is not lost, an
# echo this system cannot place shows up as a second bubble.
RSpec.describe "outbound sends and their echoes" do
  let(:base) { "https://graph.instagram.com/v21.0" }
  let!(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "TOKEN")
  end
  let!(:conversation) do
    InstagramConnect::Conversation.locate(account: account, igsid: "CUST").tap do |thread|
      thread.update!(last_inbound_at: 1.hour.ago, profile_synced_at: Time.current)
    end
  end

  def pending(body:, **attrs)
    conversation.messages.create!(direction: "outbound", status: "pending", kind: "dm",
                                  source: "manual", body: body, **attrs)
  end

  def ok(id)
    { status: 200, body: { message_id: id }.to_json }
  end

  def stub_sends(*responses)
    stub_request(:post, "#{base}/me/messages").to_return(*responses)
  end

  def echo(mid:, text: nil, at: Time.current, attachment: false, to: "CUST")
    message = { "mid" => mid, "is_echo" => true }
    message["text"] = text if text
    message["attachments"] = [ { "type" => "image", "payload" => {} } ] if attachment
    InstagramConnect::Ingest.call(payload: { "object" => "instagram", "entry" => [ {
      "id" => "IGACC",
      "messaging" => [ { "sender" => { "id" => "IGACC" }, "recipient" => { "id" => to },
                         "timestamp" => (at.to_f * 1000).to_i, "message" => message } ]
    } ] })
  end

  def send_now(message)
    InstagramConnect::SendMessageJob.perform_now(message.id)
    message.reload
  end

  def bubbles
    conversation.messages.count
  end

  describe "a reply that takes more than one send" do
    it "keeps one bubble for a photo with a caption" do
      message = pending(body: "Here is the itinerary", attachment_upload_id: "att-1")
      stub_sends(ok("mid-photo"), ok("mid-caption"))
      send_now(message)

      expect { echo(mid: "mid-photo", attachment: true) }.not_to change { bubbles }
      expect { echo(mid: "mid-caption", text: "Here is the itinerary") }.not_to change { bubbles }
    end

    it "keeps one bubble for a reply split into three parts" do
      body = "#{'word ' * 500}end"
      parts = InstagramConnect::TextSplitter.split(body)
      message = pending(body: body)
      stub_sends(ok("mid-1"), ok("mid-2"), ok("mid-3"))
      send_now(message)

      expect(parts.size).to eq(3)
      expect {
        parts.each_with_index { |text, index| echo(mid: "mid-#{index + 1}", text: text) }
      }.not_to change { bubbles }
      expect(message.reload.status).to eq("sent")
    end

    it "records every send, with Meta's id for each" do
      message = pending(body: "#{'word ' * 300}end")
      stub_sends(ok("mid-1"), ok("mid-2"))
      send_now(message)

      expect(message.sends.order(:part).pluck(:part, :outcome, :ig_message_id))
        .to eq([ [ 0, "sent", "mid-1" ], [ 1, "sent", "mid-2" ] ])
    end
  end

  describe "a send whose answer never arrives" do
    it "does not leave the message sending" do
      message = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)

      message = send_now(message)

      expect(message.status).to eq("failed")
      expect(message.failure_reason).to eq("stalled")
      expect(message.sends.sole.outcome).to eq("unknown")
    end

    it "sends exactly once: an unknown outcome is never retried automatically" do
      message = pending(body: "hello")
      stub = stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)

      send_now(message)
      InstagramConnect::SendMessageJob.perform_now(message.id)

      expect(stub).to have_been_requested.once
    end

    it "is confirmed by the echo that arrives while it waits, with no second bubble" do
      message = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages").to_return do
        echo(mid: "mid-echo", text: "hello")
        raise Net::ReadTimeout
      end

      expect { message = send_now(message) }.not_to change { bubbles }

      expect(message.status).to eq("sent")
      expect(message.ig_message_id).to eq("mid-echo")
      expect(message.failure_reason).to be_nil
    end

    it "is confirmed by an echo that arrives after it was marked stalled" do
      message = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)
      message = send_now(message)

      expect { echo(mid: "mid-late", text: "hello") }.not_to change { bubbles }

      message.reload
      expect(message.status).to eq("sent")
      expect(message.ig_message_id).to eq("mid-late")
      expect(message.error_message).to be_nil
    end

    it "is confirmed by an echo delivered an hour late, on Meta's own timestamp" do
      message = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)
      message = send_now(message)
      sent_at = message.sends.sole.started_at

      travel_to(1.hour.from_now) do
        expect { echo(mid: "mid-late", text: "hello", at: sent_at + 2.seconds) }.not_to change { bubbles }
      end

      expect(message.reload.status).to eq("sent")
    end
  end

  describe "what an echo is never matched to" do
    def stalled(body)
      message = pending(body: body)
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)
      send_now(message)
    end

    it "another thread's message with the same text" do
      message = stalled("hello")
      other = InstagramConnect::Conversation.locate(account: account, igsid: "OTHER")
      other.update!(profile_synced_at: Time.current)

      echo(mid: "mid-x", text: "hello", to: "OTHER")

      expect(message.reload.status).to eq("failed")
      expect(other.messages.count).to eq(1)
    end

    it "another account's message with the same text" do
      message = stalled("hello")
      rival = InstagramConnect::Account.create!(ig_user_id: "IGRIVAL", auth_path: "instagram_login", access_token: "t")
      InstagramConnect::Ingest.call(payload: { "object" => "instagram", "entry" => [ {
        "id" => "IGRIVAL",
        "messaging" => [ { "sender" => { "id" => "IGRIVAL" }, "recipient" => { "id" => "CUST" },
                           "timestamp" => (Time.current.to_f * 1000).to_i,
                           "message" => { "mid" => "mid-x", "is_echo" => true, "text" => "hello" } } ]
      } ] })

      expect(message.reload.status).to eq("failed")
      expect(rival.conversations.sole.messages.count).to eq(1)
    end

    it "a message with different text" do
      message = stalled("hello")

      expect { echo(mid: "mid-x", text: "hello there") }.to change { bubbles }.by(1)
      expect(message.reload.status).to eq("failed")
    end

    it "a message sent outside the echo's timestamp window" do
      message = stalled("hello")

      expect { echo(mid: "mid-x", text: "hello", at: 5.minutes.from_now) }.to change { bubbles }.by(1)
      expect(message.reload.status).to eq("failed")
    end

    it "anything, when the echo carries no timestamp" do
      message = stalled("hello")

      InstagramConnect::Ingest.call(payload: { "object" => "instagram", "entry" => [ {
        "id" => "IGACC",
        "messaging" => [ { "sender" => { "id" => "IGACC" }, "recipient" => { "id" => "CUST" },
                           "message" => { "mid" => "mid-x", "is_echo" => true, "text" => "hello" } } ]
      } ] })

      expect(message.reload.status).to eq("failed")
    end

    it "a send Meta refused, or one that never left" do
      refused = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages")
        .to_return(status: 400, body: { error: { message: "no", code: 10 } }.to_json)
      send_now(refused)

      expect { echo(mid: "mid-x", text: "hello") }.to change { bubbles }.by(1)
      expect(refused.reload.status).to eq("failed")
    end

    it "an inbound message that happens to say the same thing" do
      message = stalled("hello")

      InstagramConnect::Ingest.call(payload: { "object" => "instagram", "entry" => [ {
        "id" => "IGACC",
        "messaging" => [ { "sender" => { "id" => "CUST" }, "recipient" => { "id" => "IGACC" },
                           "timestamp" => (Time.current.to_f * 1000).to_i,
                           "message" => { "mid" => "mid-in", "text" => "hello" } } ]
      } ] })

      expect(message.reload.status).to eq("failed")
      expect(conversation.messages.inbound.count).to eq(1)
    end

    it "either of two identical messages still unconfirmed: the match is ambiguous" do
      first = stalled("ok")
      second = stalled("ok")

      expect { echo(mid: "mid-x", text: "ok") }.to change { bubbles }.by(1)

      expect(first.reload.status).to eq("failed")
      expect(second.reload.status).to eq("failed")
      expect(InstagramConnect::MessageSend.where.not(ig_message_id: nil)).to be_empty
    end
  end

  describe "identical messages sent one after the other" do
    it "each take their own echo" do
      first = pending(body: "ok")
      second = pending(body: "ok")
      stub_sends(ok("mid-1"), ok("mid-2"))
      send_now(first)
      send_now(second)

      expect { echo(mid: "mid-1", text: "ok") }.not_to change { bubbles }
      expect { echo(mid: "mid-2", text: "ok") }.not_to change { bubbles }
      expect(first.reload.ig_message_id).to eq("mid-1")
      expect(second.reload.ig_message_id).to eq("mid-2")
    end
  end

  describe "an echo that beats the HTTP answer" do
    it "does not strand the message, and adds no bubble" do
      message = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages").to_return do
        echo(mid: "mid-fast", text: "hello")
        ok("mid-fast")
      end

      expect { message = send_now(message) }.not_to change { bubbles }

      expect(message.status).to eq("sent")
      expect(message.ig_message_id).to eq("mid-fast")
    end

    it "does not strand the message when the echo could not be placed and took the id for itself" do
      message = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages").to_return do
        echo(mid: "mid-fast", text: "hello", at: 10.minutes.ago)
        ok("mid-fast")
      end

      message = send_now(message)

      expect(message.status).to eq("sent")
      expect(message.ig_message_id).to be_nil
      expect(message.sends.sole.ig_message_id).to eq("mid-fast")
    end
  end

  describe "an echo and the HTTP answer writing at the same moment" do
    it "finds the send by id when the answer stamped it first" do
      message = pending(body: "hello")
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)
      message = send_now(message)
      allow_any_instance_of(InstagramConnect::MessageSend).to receive(:confirm!).and_wrap_original do |original, mid|
        InstagramConnect::MessageSend.where(id: message.sends.sole.id).update_all(ig_message_id: mid)
        original.call(mid)
      end

      expect { echo(mid: "mid-1", text: "hello") }.not_to change { bubbles }
      expect(message.reload.status).to eq("sent")
    end

    it "never puts one Meta id on two sends" do
      first = pending(body: "one")
      second = pending(body: "two")
      stub_sends(ok("mid-1"))
      send_now(first)
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)
      send_now(second)

      expect(second.sends.sole.confirm!("mid-1")).to be(false)
      expect(second.sends.sole.reload.ig_message_id).to be_nil
    end

    it "keeps a send's outcome when Meta repeats an id it already gave" do
      message = pending(body: "caption", attachment_upload_id: "att-1")
      stub_sends(ok("same-id"), ok("same-id"))

      message = send_now(message)

      expect(message.status).to eq("sent")
      expect(message.sends.order(:part).pluck(:outcome, :ig_message_id))
        .to eq([ [ "sent", "same-id" ], [ "sent", nil ] ])
    end
  end

  describe "a connection that was never made" do
    [ Net::OpenTimeout, Errno::ECONNREFUSED, SocketError ].each do |error|
      it "fails as not sent on #{error}, which is safe to retry" do
        message = pending(body: "hello")
        stub_request(:post, "#{base}/me/messages").to_raise(error)

        message = send_now(message)

        expect(message.status).to eq("failed")
        expect(message.failure_reason).to eq("network_error")
        expect(message.sends.sole.outcome).to eq("not_sent")
      end
    end
  end

  describe "an operator's retry" do
    it "skips a part an echo has since confirmed, and sends the rest" do
      body = "#{'word ' * 300}end"
      first, second = InstagramConnect::TextSplitter.split(body)
      message = pending(body: body)
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)
      message = send_now(message)
      echo(mid: "mid-1", text: first)
      expect(message.reload.status).to eq("failed")

      WebMock.reset!
      resend = stub_request(:post, "#{base}/me/messages")
               .with(body: hash_including("message" => { "text" => second })).to_return(ok("mid-2"))
      message.update!(status: "pending", failure_reason: nil, error_message: nil)
      message = send_now(message)

      expect(resend).to have_been_requested.once
      expect(message.status).to eq("sent")
      expect(message.delivered_parts_count).to eq(2)
    end

    it "skips an attachment an echo has since confirmed" do
      message = pending(body: "caption", attachment_upload_id: "att-1")
      stub_request(:post, "#{base}/me/messages").to_raise(Net::ReadTimeout)
      message = send_now(message)
      echo(mid: "mid-photo", attachment: true)

      WebMock.reset!
      caption = stub_request(:post, "#{base}/me/messages")
                .with(body: hash_including("message" => { "text" => "caption" })).to_return(ok("mid-caption"))
      message.update!(status: "pending", failure_reason: nil, error_message: nil)
      message = send_now(message)

      expect(caption).to have_been_requested.once
      expect(message.status).to eq("sent")
      expect(message.attachment_delivered_at).to be_present
    end
  end

  include ActiveSupport::Testing::TimeHelpers
end
