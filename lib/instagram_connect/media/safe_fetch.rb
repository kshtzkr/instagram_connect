require "ipaddr"
require "net/http"
require "openssl"
require "resolv"
require "uri"

module InstagramConnect
  module Media
    # Downloads a file from a URL this system did not choose.
    #
    # The URL of an inbound attachment arrives in a webhook. A server that
    # fetches whatever URL it is handed can be pointed at its own network —
    # a cloud metadata endpoint, an internal admin page, localhost. So the
    # fetch is done here, under two layers that are deliberately separate:
    #
    #   1. The SSRF guard, always on. HTTPS on port 443 only; every address
    #      the host resolves to must be public; the connection goes to the
    #      address that was checked, so a second DNS answer cannot redirect
    #      it; each redirect starts again from the top; the body is counted
    #      as it streams and cut off at the limit. This protects the host's
    #      network. It says nothing about whether the far end is Meta.
    #
    #   2. Trusted hosts, config.media_allowed_hosts. A policy about who to
    #      download from at all, and empty unless the host sets it.
    #
    # Transport errors are raised, as any network call raises them. Everything
    # else comes back as a Response a caller can record.
    class SafeFetch
      Response = Struct.new(:ok, :status, :body, :content_type, :error, keyword_init: true) do
        def ok? = ok
      end

      # Refused by the guard or the policy, with the reason as its message.
      class Blocked < InstagramConnect::Error; end

      MAX_REDIRECTS = 3
      OPEN_TIMEOUT = 10
      READ_TIMEOUT = 30
      REDIRECTS = %w[301 302 303 307 308].freeze

      # Every block in the IANA IPv4 Special-Purpose Address Registry, plus
      # multicast (224.0.0.0/4), which has a registry of its own. Checked
      # against the registry on 2026-12-26.
      BLOCKED_IPV4 = %w[
        0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
        192.0.0.0/24 192.0.2.0/24 192.31.196.0/24 192.52.193.0/24 192.88.99.0/24
        192.168.0.0/16 192.175.48.0/24 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24
        224.0.0.0/4 240.0.0.0/4
      ].map { |block| IPAddr.new(block) }.freeze

      # IPv6 is allowed only inside global unicast, minus the special-purpose
      # blocks the IANA IPv6 registry places there. Default deny, so loopback,
      # unspecified, IPv4-mapped and IPv4-compatible addresses, NAT64, discard,
      # SRv6, unique-local, link-local, site-local and multicast are all
      # refused without being listed — as is anything assigned later.
      GLOBAL_UNICAST_IPV6 = IPAddr.new("2000::/3")
      BLOCKED_IPV6 = %w[
        2001::/23 2001:db8::/32 2002::/16 2620:4f:8000::/48 3fff::/20
      ].map { |block| IPAddr.new(block) }.freeze

      class << self
        # Host name to addresses. A class attribute so specs can stand in for DNS.
        attr_writer :resolver

        def resolver
          @resolver ||= ->(host) { Resolv.getaddresses(host) }
        end

        def call(url, max_bytes:, headers: {}, headers_for: nil, config: InstagramConnect.configuration)
          new(config, max_bytes, headers, headers_for).fetch(url)
        rescue Blocked => e
          Response.new(ok: false, error: e.message)
        end

        def public_address?(address)
          ip = IPAddr.new(address.to_s)
          return BLOCKED_IPV4.none? { |block| block.include?(ip) } if ip.ipv4?

          GLOBAL_UNICAST_IPV6.include?(ip) && BLOCKED_IPV6.none? { |block| block.include?(ip) }
        rescue IPAddr::InvalidAddressError
          false
        end
      end

      def initialize(config, max_bytes, headers, headers_for)
        @config = config
        @max_bytes = max_bytes.to_i
        @headers = headers
        @headers_for = headers_for
      end

      def fetch(url, hops = 0)
        uri = parse(url)
        address = vet(uri)
        # Caller headers (a bearer token) go to one host only, never onward.
        @headers_for ||= uri.hostname
        headers = uri.hostname == @headers_for ? @headers : {}

        get(uri, address, headers) do |response|
          next follow(uri, response, hops) if REDIRECTS.include?(response.code)
          next Response.new(ok: false, status: response.code.to_i, error: "http_#{response.code}") unless response.is_a?(Net::HTTPSuccess)

          Response.new(ok: true, status: response.code.to_i, body: read(response),
                       content_type: response["content-type"])
        end
      end

      private

      def parse(url)
        URI.parse(url.to_s)
      rescue URI::InvalidURIError
        raise Blocked, "invalid_url"
      end

      # The guard, then the policy. Returns the one address to connect to.
      def vet(uri)
        raise Blocked, "scheme_not_https" unless uri.is_a?(URI::HTTPS)
        raise Blocked, "port_not_allowed" unless uri.port == 443

        host = uri.hostname.to_s
        raise Blocked, "host_not_trusted:#{host}" unless trusted?(host)

        addresses = self.class.resolver.call(host)
        # No answer is a network failure, raised like any other so the caller
        # can retry. A resolver having a bad moment is not a reason to refuse
        # a file for good.
        raise SocketError, "#{host} did not resolve" if addresses.empty?
        # Every address, not just the first: a name that answers with one
        # public and one internal address is not a public name.
        raise Blocked, "address_not_public:#{host}" unless addresses.all? { |a| self.class.public_address?(a) }

        addresses.first.to_s
      end

      def trusted?(host)
        allowed = Array(@config.media_allowed_hosts)
        allowed.empty? || allowed.any? { |name| host == name || host.end_with?(".#{name}") }
      end

      def get(uri, address, headers)
        proxy = @config.media_proxy && URI.parse(@config.media_proxy.to_s)
        # An explicit nil turns off proxies taken from the environment. A host
        # that needs one names it in config.media_proxy; the proxy then
        # resolves the name itself, so the address pinned here is not used.
        http = Net::HTTP.new(uri.hostname, uri.port, proxy&.host, proxy&.port, proxy&.user, proxy&.password)
        http.use_ssl = true
        # The connection goes to the checked address, while the host name stays
        # the one TLS verifies the certificate against.
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.ipaddr = address unless proxy
        http.open_timeout = OPEN_TIMEOUT
        http.read_timeout = READ_TIMEOUT

        result = nil
        http.start do |connection|
          connection.request_get(uri.request_uri, headers) { |response| result = yield(response) }
        end
        result
      end

      def follow(uri, response, hops)
        raise Blocked, "too_many_redirects" if hops >= MAX_REDIRECTS

        fetch(URI.join(uri, response["location"].to_s), hops + 1)
      end

      # Counted as it arrives, so a body larger than the limit is cut off
      # rather than held. Content-Length is only a shortcut: it can be absent,
      # or wrong.
      def read(response)
        raise Blocked, "too_large:#{response['content-length']}" if response["content-length"].to_i > @max_bytes

        body = +"".b
        response.read_body do |chunk|
          body << chunk
          raise Blocked, "too_large:#{body.bytesize}" if body.bytesize > @max_bytes
        end
        body
      end
    end
  end
end
