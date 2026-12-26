require "instagram_connect"

# The URL of an inbound attachment arrives in a webhook. A server that fetches
# whatever it is handed can be pointed at its own network, so this is the one
# place a file is downloaded from, and these pin what it refuses.
RSpec.describe InstagramConnect::Media::SafeFetch do
  let(:config) { InstagramConnect::Configuration.new }
  let(:url) { "https://cdn.example/a.jpg" }

  def fetch(target = url, max_bytes: 1024, **options)
    described_class.call(target, max_bytes: max_bytes, config: config, **options)
  end

  def resolve(table)
    described_class.resolver = ->(host) { Array(table.fetch(host, [])) }
  end

  # Every Net::HTTP the fetch builds, with the arguments it was built from.
  def connections
    built = []
    allow(Net::HTTP).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |http| built << [ http, args ] }
    end
    built
  end

  def only(built)
    expect(built.size).to eq(1)
    built.first
  end

  describe "the address policy" do
    # The IANA IPv4 Special-Purpose Address Registry, as read on 2026-12-26.
    IANA_IPV4 = %w[
      0.0.0.0/8 0.0.0.0/32 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
      192.0.0.0/24 192.0.0.0/29 192.0.0.8/32 192.0.0.9/32 192.0.0.10/32 192.0.0.170/32 192.0.0.171/32
      192.0.2.0/24 192.31.196.0/24 192.52.193.0/24 192.88.99.0/24 192.88.99.2/32 192.168.0.0/16
      192.175.48.0/24 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 240.0.0.0/4 255.255.255.255/32
    ].freeze

    # The IANA IPv6 Special-Purpose Address Registry, as read on 2026-12-26.
    IANA_IPV6 = %w[
      ::1/128 ::/128 ::ffff:0:0/96 64:ff9b::/96 64:ff9b:1::/48 100::/64 100:0:0:1::/64 2001::/23
      2001::/32 2001:1::1/128 2001:1::2/128 2001:1::3/128 2001:2::/48 2001:3::/32 2001:4:112::/48
      2001:10::/28 2001:20::/28 2001:30::/28 2001:db8::/32 2002::/16 2620:4f:8000::/48 3fff::/20
      5f00::/16 fc00::/7 fe80::/10
    ].freeze

    (IANA_IPV4 + IANA_IPV6).each do |block|
      it "refuses both ends of the registry block #{block}" do
        range = IPAddr.new(block).to_range

        expect(described_class.public_address?(range.first.to_s)).to be(false)
        expect(described_class.public_address?(range.last.to_s)).to be(false)
      end
    end

    {
      "multicast" => %w[224.0.0.1 239.255.255.250 ff02::1],
      "IPv4-mapped loopback" => %w[::ffff:127.0.0.1],
      "IPv4-mapped private" => %w[::ffff:10.0.0.1 ::ffff:192.168.1.1],
      "IPv4-mapped metadata endpoint" => %w[::ffff:169.254.169.254],
      "IPv4-mapped public, which nothing genuine answers with" => %w[::ffff:8.8.8.8],
      "IPv4-compatible" => %w[::127.0.0.1 ::10.0.0.1],
      "NAT64 of the metadata endpoint" => %w[64:ff9b::a9fe:a9fe],
      "6to4 of the metadata endpoint" => %w[2002:a9fe:a9fe::1],
      "Teredo" => %w[2001:0:4136:e378:8000:63bf:3fff:fdd2],
      "deprecated site-local" => %w[fec0::1],
      "unique-local" => %w[fd12:3456:789a::1],
      "an interface-scoped address" => %w[fe80::1%en0],
      "something that is not an address" => [ "not-an-ip", "", "999.1.1.1" ]
    }.each do |kind, addresses|
      addresses.each do |address|
        it "refuses #{kind}: #{address.inspect}" do
          expect(described_class.public_address?(address)).to be(false)
        end
      end
    end

    %w[93.184.216.34 8.8.8.8 31.13.64.35 2606:4700:4700::1111 2a03:2880:f003:c07:face:b00c:0:2].each do |address|
      it "allows the public address #{address}" do
        expect(described_class.public_address?(address)).to be(true)
      end
    end
  end

  describe "what it refuses before connecting" do
    after { expect(a_request(:any, //)).not_to have_been_made }

    it "plain http" do
      expect(fetch("http://cdn.example/a.jpg").error).to eq("scheme_not_https")
    end

    it "a scheme that is not a web address at all" do
      expect(fetch("file:///etc/passwd").error).to eq("scheme_not_https")
    end

    it "a port other than 443" do
      expect(fetch("https://cdn.example:8443/a.jpg").error).to eq("port_not_allowed")
    end

    it "a URL that does not parse" do
      expect(fetch("https://cdn exa mple/a.jpg").error).to eq("invalid_url")
    end

    it "a name that resolves to an internal address" do
      resolve("cdn.example" => "10.0.0.5")

      expect(fetch.error).to eq("address_not_public:cdn.example")
    end

    it "a name with one public and one internal answer" do
      resolve("cdn.example" => %w[93.184.216.34 169.254.169.254])

      expect(fetch.error).to eq("address_not_public:cdn.example")
    end

    context "with the real resolver, which answers a literal address with itself" do
      before { described_class.resolver = nil }

      it "the loopback address written as a literal" do
        expect(fetch("https://127.0.0.1/a.jpg").error).to eq("address_not_public:127.0.0.1")
      end

      it "the cloud metadata endpoint" do
        expect(fetch("https://169.254.169.254/latest/meta-data/").error)
          .to eq("address_not_public:169.254.169.254")
      end

      it "an IPv6 loopback literal" do
        expect(fetch("https://[::1]/a.jpg").error).to eq("address_not_public:::1")
      end
    end
  end

  describe "a download that is allowed" do
    it "returns the bytes, the declared type and the status" do
      stub_request(:get, url).to_return(status: 200, body: "BYTES", headers: { "Content-Type" => "image/jpeg" })

      response = fetch

      expect(response).to be_ok
      expect(response.to_h).to include(status: 200, body: "BYTES", content_type: "image/jpeg", error: nil)
    end

    it "reports an HTTP failure with its status" do
      stub_request(:get, url).to_return(status: 404, body: "gone")

      expect(fetch.to_h).to include(ok: false, status: 404, error: "http_404")
    end

    it "raises transport errors, as any network call does" do
      stub_request(:get, url).to_raise(Net::ReadTimeout)

      expect { fetch }.to raise_error(Net::ReadTimeout)
    end

    # A resolver that answers nothing may only be having a bad moment. That is
    # a network failure to retry, not a URL to refuse for good.
    it "raises, rather than refuses, when the name does not resolve" do
      resolve({})

      expect { fetch }.to raise_error(SocketError, /cdn\.example/)
      expect(a_request(:any, //)).not_to have_been_made
    end
  end

  describe "the connection" do
    before { stub_request(:get, url).to_return(status: 200, body: "BYTES") }

    it "goes to the address that was checked, with the host name kept for TLS" do
      built = connections

      fetch
      http, = only(built)

      expect(http.ipaddr).to eq("93.184.216.34")
      expect(http.address).to eq("cdn.example")
      expect(http.use_ssl?).to be(true)
      expect(http.verify_mode).to eq(OpenSSL::SSL::VERIFY_PEER)
      expect(http.verify_hostname).not_to be(false)
      expect(http.open_timeout).to eq(10)
      expect(http.read_timeout).to eq(30)
    end

    it "is not moved by a second DNS answer: the name is resolved once" do
      answers = [ [ "93.184.216.34" ], [ "10.0.0.5" ] ]
      lookups = 0
      described_class.resolver = lambda { |_host|
        lookups += 1
        answers.shift
      }
      built = connections

      expect(fetch).to be_ok
      expect(lookups).to eq(1)
      expect(only(built).first.ipaddr).to eq("93.184.216.34")
    end

    it "ignores a proxy named in the environment" do
      original = ENV.to_h.slice("https_proxy", "HTTPS_PROXY", "http_proxy")
      ENV["https_proxy"] = ENV["HTTPS_PROXY"] = ENV["http_proxy"] = "http://proxy.internal:3128"
      built = connections

      fetch
      http, args = only(built)

      expect(args[2]).to be_nil
      expect(http.proxy?).to be(false)
    ensure
      %w[https_proxy HTTPS_PROXY http_proxy].each { |key| ENV[key] = original[key] }
    end

    it "uses the proxy a host names explicitly, and leaves name resolution to it" do
      config.media_proxy = "http://user:secret@proxy.internal:3128"
      built = connections

      expect(fetch).to be_ok
      http, = only(built)

      expect(http.proxy?).to be(true)
      expect([ http.proxy_address, http.proxy_port, http.proxy_user, http.proxy_pass ])
        .to eq([ "proxy.internal", 3128, "user", "secret" ])
      expect(http.ipaddr).to be_nil
    end
  end

  describe "redirects" do
    def redirect(from, to, status: 302)
      stub_request(:get, from).to_return(status: status, headers: { "Location" => to })
    end

    it "are followed, each to its own checked address" do
      redirect(url, "https://cdn2.example/b.jpg")
      stub_request(:get, "https://cdn2.example/b.jpg").to_return(status: 200, body: "BYTES")
      resolve("cdn.example" => "93.184.216.34", "cdn2.example" => "31.13.64.35")
      built = connections

      expect(fetch.body).to eq("BYTES")
      expect(built.map { |http, _| http.ipaddr }).to eq(%w[93.184.216.34 31.13.64.35])
    end

    it "to a relative location stay on the same host" do
      redirect(url, "/b.jpg", status: 301)
      stub_request(:get, "https://cdn.example/b.jpg").to_return(status: 200, body: "BYTES")

      expect(fetch.body).to eq("BYTES")
    end

    it "to an internal address are refused, and never requested" do
      redirect(url, "https://internal.example/admin")
      internal = stub_request(:get, "https://internal.example/admin")
      resolve("cdn.example" => "93.184.216.34", "internal.example" => "10.0.0.5")

      expect(fetch.error).to eq("address_not_public:internal.example")
      expect(internal).not_to have_been_requested
    end

    it "to the metadata endpoint are refused" do
      redirect(url, "https://169.254.169.254/latest/meta-data/")
      described_class.resolver = ->(host) { host == "cdn.example" ? [ "93.184.216.34" ] : Resolv.getaddresses(host) }

      expect(fetch.error).to eq("address_not_public:169.254.169.254")
    end

    it "to plain http are refused" do
      redirect(url, "http://cdn.example/b.jpg")

      expect(fetch.error).to eq("scheme_not_https")
    end

    it "are followed three times" do
      redirect(url, "https://cdn.example/1")
      redirect("https://cdn.example/1", "https://cdn.example/2", status: 307)
      redirect("https://cdn.example/2", "https://cdn.example/3", status: 308)
      stub_request(:get, "https://cdn.example/3").to_return(status: 200, body: "BYTES")

      expect(fetch.body).to eq("BYTES")
    end

    it "are not followed a fourth time" do
      redirect(url, "https://cdn.example/1")
      redirect("https://cdn.example/1", "https://cdn.example/2")
      redirect("https://cdn.example/2", "https://cdn.example/3", status: 303)
      redirect("https://cdn.example/3", "https://cdn.example/4")
      last = stub_request(:get, "https://cdn.example/4")

      expect(fetch.error).to eq("too_many_redirects")
      expect(last).not_to have_been_requested
    end
  end

  describe "the size limit" do
    it "refuses on a declared length over the limit" do
      stub_request(:get, url).to_return(status: 200, body: "x" * 10, headers: { "Content-Length" => "5000" })

      expect(fetch(max_bytes: 100).error).to eq("too_large:5000")
    end

    it "cuts off a body that streams past the limit, whatever was declared" do
      stub_request(:get, url).to_return(status: 200, body: "x" * 500, headers: { "Content-Length" => "50" })

      expect(fetch(max_bytes: 100).error).to eq("too_large:500")
    end

    it "accepts a body exactly at the limit" do
      stub_request(:get, url).to_return(status: 200, body: "x" * 100)

      expect(fetch(max_bytes: 100).body.bytesize).to eq(100)
    end
  end

  describe "caller headers" do
    let(:token) { { "Authorization" => "Bearer SECRET" } }

    it "go to the host the download starts at" do
      first = stub_request(:get, url).with(headers: token).to_return(status: 200, body: "BYTES")

      fetch(headers: token)

      expect(first).to have_been_requested
    end

    it "are dropped on a redirect to another host" do
      stub_request(:get, url).to_return(status: 302, headers: { "Location" => "https://other.example/b.jpg" })
      stub_request(:get, "https://other.example/b.jpg").to_return(status: 200, body: "BYTES")

      expect(fetch(headers: token)).to be_ok
      expect(a_request(:get, "https://other.example/b.jpg")
        .with { |request| request.headers.key?("Authorization") }).not_to have_been_made
    end

    it "are never sent when the download starts somewhere other than the host they belong to" do
      stub_request(:get, url).to_return(status: 200, body: "BYTES")

      fetch(headers: token, headers_for: "graph.instagram.com")

      expect(a_request(:get, url).with { |request| request.headers.key?("Authorization") })
        .not_to have_been_made
    end
  end

  describe "trusted hosts, a separate policy from the guard above" do
    before do
      config.media_allowed_hosts = [ "fbcdn.net" ]
      stub_request(:get, %r{\Ahttps://[a-z.]*fbcdn\.net/}).to_return(status: 200, body: "BYTES")
    end

    it "allows a listed host and its subdomains" do
      expect(fetch("https://fbcdn.net/a.jpg")).to be_ok
      expect(fetch("https://scontent.xx.fbcdn.net/a.jpg")).to be_ok
    end

    it "refuses any other host, public or not" do
      expect(fetch("https://cdn.example/a.jpg").error).to eq("host_not_trusted:cdn.example")
    end

    it "is not fooled by a name that merely ends the same way" do
      expect(fetch("https://evilfbcdn.net/a.jpg").error).to eq("host_not_trusted:evilfbcdn.net")
    end

    it "applies to a redirect too" do
      stub_request(:get, "https://fbcdn.net/r").to_return(status: 302, headers: { "Location" => url })

      expect(fetch("https://fbcdn.net/r").error).to eq("host_not_trusted:cdn.example")
    end

    it "is off unless a host sets it" do
      config.media_allowed_hosts = []
      stub_request(:get, url).to_return(status: 200, body: "BYTES")

      expect(fetch).to be_ok
      expect(InstagramConnect::Configuration.new.media_allowed_hosts).to eq([])
    end
  end

  it "resolves through the system resolver unless told otherwise" do
    described_class.resolver = nil

    expect(described_class.resolver.call("203.0.113.9")).to eq([ "203.0.113.9" ])
  end
end
