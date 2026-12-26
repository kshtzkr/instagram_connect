require "rails_helper"

# The two places the gem downloads a file from a URL it was handed: an inbound
# attachment, and Client#fetch_media_binary. Both go through Media::SafeFetch.
RSpec.describe "media downloads" do
  let(:account) do
    InstagramConnect::Account.create!(ig_user_id: "IGACC", auth_path: "instagram_login", access_token: "TOKEN")
  end
  let(:conversation) { InstagramConnect::Conversation.locate(account: account, igsid: "CUST") }
  let(:message) do
    conversation.messages.create!(direction: "inbound", status: "received", kind: "dm",
                                  media_status: "pending", sent_at: Time.current)
  end
  let(:jpeg) { "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00#{'padding' * 20}".b }

  def attachment(url)
    InstagramConnect::MessageAttachment.create!(message: message, position: 0, kind: "image",
                                                state: "pending", source_url: url)
  end

  def fetch(url)
    record = attachment(url)
    InstagramConnect::FetchMediaJob.perform_now(record.id)
    record.reload
  end

  describe InstagramConnect::FetchMediaJob do
    it "refuses a plain-http link, and says why on the attachment" do
      record = fetch("http://cdn.example/a.jpg")

      expect(record.state).to eq("unavailable")
      expect(record.error).to eq("scheme_not_https")
      expect(message.reload.media_status).to eq("unavailable")
      expect(a_request(:any, //)).not_to have_been_made
    end

    it "refuses a link that resolves to an internal address" do
      InstagramConnect::Media::SafeFetch.resolver = ->(_host) { [ "169.254.169.254" ] }

      record = fetch("https://cdn.example/a.jpg")

      expect(record.error).to eq("address_not_public:cdn.example")
      expect(a_request(:any, //)).not_to have_been_made
    end

    it "cuts off a file larger than the host's limit instead of holding it" do
      InstagramConnect.configuration.media_max_bytes = 64
      stub_request(:get, "https://cdn.example/a.jpg").to_return(status: 200, body: jpeg)

      expect(fetch("https://cdn.example/a.jpg").error).to eq("too_large:#{jpeg.bytesize}")
    end

    it "follows a redirect to another public host" do
      stub_request(:get, "https://cdn.example/a.jpg")
        .to_return(status: 302, headers: { "Location" => "https://edge.example/a.jpg" })
      stub_request(:get, "https://edge.example/a.jpg")
        .to_return(status: 200, body: jpeg, headers: { "Content-Type" => "image/jpeg" })

      expect(fetch("https://cdn.example/a.jpg").state).to eq("attached")
    end

    it "marks the attachment unavailable when storage refuses the file" do
      stub_request(:get, "https://cdn.example/a.jpg")
        .to_return(status: 200, body: jpeg, headers: { "Content-Type" => "image/jpeg" })
      allow_any_instance_of(ActiveStorage::Attached::One).to receive(:attach).and_raise("disk full")

      record = fetch("https://cdn.example/a.jpg")

      expect(record.state).to eq("unavailable")
      expect(record.error).to eq("error:RuntimeError")
      expect(message.reload.media_status).to eq("unavailable")
    end

    # Instagram's links cannot be fetched again later, so a passing network
    # fault must be retried rather than recorded as the file's final state.
    [ OpenSSL::SSL::SSLError, Errno::ENETUNREACH, Net::WriteTimeout ].each do |error|
      it "retries on #{error} instead of giving the file up" do
        stub_request(:get, "https://cdn.example/a.jpg").to_raise(error)
        record = attachment("https://cdn.example/a.jpg")

        expect { InstagramConnect::FetchMediaJob.perform_now(record.id) }
          .to have_enqueued_job(InstagramConnect::FetchMediaJob).with(record.id)
        expect(record.reload.state).to eq("pending")
      end
    end

    it "retries when the name does not resolve" do
      InstagramConnect::Media::SafeFetch.resolver = ->(_host) { [] }
      record = attachment("https://cdn.example/a.jpg")

      expect { InstagramConnect::FetchMediaJob.perform_now(record.id) }
        .to have_enqueued_job(InstagramConnect::FetchMediaJob).with(record.id)
      expect(record.reload.state).to eq("pending")
    end

    it "gives the file up, saying why, once the retries are spent" do
      stub_request(:get, "https://cdn.example/a.jpg").to_raise(OpenSSL::SSL::SSLError)
      record = attachment("https://cdn.example/a.jpg")

      perform_enqueued_jobs { InstagramConnect::FetchMediaJob.perform_later(record.id) }

      expect(record.reload.state).to eq("unavailable")
      expect(record.error).to eq("transport:OpenSSL::SSL::SSLError")
    end

    it "sends no credentials with the download" do
      stub_request(:get, "https://cdn.example/a.jpg")
        .to_return(status: 200, body: jpeg, headers: { "Content-Type" => "image/jpeg" })

      fetch("https://cdn.example/a.jpg")

      expect(a_request(:get, "https://cdn.example/a.jpg")
        .with { |request| request.headers.key?("Authorization") }).not_to have_been_made
    end
  end

  describe InstagramConnect::Client, "#fetch_media_binary" do
    let(:client) { account.client }
    let(:with_token) { ->(request) { request.headers["Authorization"] == "Bearer TOKEN" } }

    it "sends the token to the account's own Graph host" do
      graph = stub_request(:get, "https://graph.instagram.com/v21.0/media/1")
              .with(headers: { "Authorization" => "Bearer TOKEN" })
              .to_return(status: 200, body: "BYTES", headers: { "Content-Type" => "image/jpeg" })

      result = client.fetch_media_binary(url: "https://graph.instagram.com/v21.0/media/1")

      expect(graph).to have_been_requested
      expect(result.data).to include(body: "BYTES", mime: "image/jpeg", size: 5)
    end

    it "never sends the token to any other host" do
      stub_request(:get, "https://cdn.example/a.jpg").to_return(status: 200, body: "BYTES")

      expect(client.fetch_media_binary(url: "https://cdn.example/a.jpg")).to be_success
      expect(a_request(:get, "https://cdn.example/a.jpg").with(&with_token)).not_to have_been_made
    end

    it "drops the token when the Graph host redirects to a CDN" do
      stub_request(:get, "https://graph.instagram.com/v21.0/media/1")
        .to_return(status: 302, headers: { "Location" => "https://cdn.example/a.jpg" })
      stub_request(:get, "https://cdn.example/a.jpg").to_return(status: 200, body: "BYTES")

      expect(client.fetch_media_binary(url: "https://graph.instagram.com/v21.0/media/1")).to be_success
      expect(a_request(:get, "https://cdn.example/a.jpg").with(&with_token)).not_to have_been_made
    end

    it "answers a failure Result, with the reason, for a URL the guard refuses" do
      result = client.fetch_media_binary(url: "http://cdn.example/a.jpg")

      expect(result).to be_failure
      expect(result.error_message).to eq("media fetch failed: scheme_not_https")
      expect(result.error_code).to be_nil
    end
  end
end
