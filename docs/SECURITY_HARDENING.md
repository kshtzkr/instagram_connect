# Security hardening

What the gem enforces by itself, what it only offers, and what is left to the
host. Each section says which of the three it is.

## Summary

| Control | State in a default install |
|---|---|
| Webhook signature (HMAC-SHA256, raw body, constant time) | Enforced |
| Webhook body limit, chunked requests included | Enforced, 10 MB |
| Message text kept out of request logs and job arguments | Enforced |
| OAuth state: single use, 10 minutes, never blank | Enforced |
| Access tokens encrypted at rest | Enforced unless `encrypt_tokens = false` |
| Stored webhooks encrypted at rest | On when the host has Active Record Encryption; see below |
| Media downloads: SSRF guard | Enforced, cannot be turned off |
| Media downloads: trusted-host list | **Off** until `media_allowed_hosts` is set |
| Bearer token sent only to the Graph host | Enforced |
| Authentication of the engine's screens | **The host's.** `require_authentication` is off |
| Isolation between connected accounts | **Off** until `account_scope` is set |

## Authentication

The engine's controllers inherit from `config.parent_controller` and run
`config.authenticate_with` if it is set. If it is not, they run no check of
their own: a host that authenticates in its parent controller is covered, and a
host that does neither has a public inbox.

To make the engine refuse when no hook is set:

```ruby
config.require_authentication = true
config.authenticate_with = -> { authenticate_user! }
```

With `require_authentication` on and no `authenticate_with`, every engine screen
answers 403. It is off by default because turning it on would lock out every
host that authenticates through its parent controller.

The webhook controller does not go through any of this. It authenticates by
signature.

## Isolation between connected accounts

By default, every operator the host lets in can read, reply to, moderate and
publish for every connected account. That was true before 0.4 and is still true
after it unless you configure this.

```ruby
# The accounts the signed-in operator may use. Run in the controller, so it can
# call current_user or anything else the controller can.
config.account_scope = -> { InstagramConnect::Account.where(id: current_user.instagram_account_ids) }
```

The callable has to return an `InstagramConnect::Account` relation. With it set:

- the inbox and comment lists show only those accounts' rows;
- a conversation or comment id belonging to another account is a 404;
- a reply, a moderation action or a publish against another account is refused
  before anything is sent to Meta;
- publishing uses the first active account in the scope.

What it does not cover, and you have to:

- **Your own controllers.** The scope applies to the engine's controllers. Code
  in the host that calls `InstagramConnect::Conversation.find(params[:id])` is
  not scoped by it.
- **Connecting an account.** Any operator who can reach `/oauth/start` can
  connect or reconnect an account. Gate that route in the host.
- **Per-action permissions.** The scope says which accounts, not which actions.
  Gate actions on the engine's controller classes if you need that.

`InstagramConnect::Doctor.production` warns while `account_scope` is unset.

## Webhooks

- The signature is checked against the bytes actually read, with the app
  secret, in constant time. A missing or wrong signature is a 401. With no app
  secret configured, nothing verifies.
- The controller reads at most `webhook_max_bytes + 1` bytes from the body
  stream before anything else touches it, and answers 413 past the limit. A
  `Content-Length` over the limit is refused without reading; a chunked request
  with no `Content-Length` is caught by the read itself.
- Rails logs a request's parameters. For the webhook controller the `entry`
  parameter, which is where message text is, is filtered. The host's own
  filters still apply.
- The verification handshake compares the verify token in constant time.

A delivery replayed with a valid signature is accepted and stored, and its
events are then refused as duplicates by the ledger's unique index. Meta itself
re-sends deliveries, so replays cannot be told from retries and are handled the
same way.

## Encryption at rest

### Access tokens

`config.encrypt_tokens` (default `true`) declares `access_token` and
`page_access_token` encrypted. If Active Record Encryption has no key, saving an
account raises. It does not fall back to plain text. Setting it to `false` is an
explicit decision to store tokens in the clear.

### Stored webhooks

A webhook is stored, whole, from the moment it is acknowledged until its events
are processed. That row contains message text. Its encryption is a separate
setting from the tokens' and never reads `encrypt_tokens`.

The contract with the host is Active Record Encryption: a primary key and
key-derivation salt configured in any way Rails supports, or a key supplied
through `config.webhook_receipt_encryption_options`, which is passed to
`encrypts` as it stands.

| `config.encrypt_webhook_receipts` | Behaviour |
|---|---|
| `true` | Required. With no key available the insert raises, the webhook answers 500 and Meta retries. Nothing is stored in the clear. |
| `false` | Off, by your choice. `Doctor.production` warns. |
| unset (default) | Encrypted if the host has Active Record Encryption configured. If it has not, stored in the clear, with one warning in the log at boot and a `Doctor.production` warning. |

The default is "encrypt if possible" rather than "require" for one reason: a
host that runs today with `encrypt_tokens = false` and no keys would otherwise
stop receiving webhooks the moment it upgraded. If you want the guarantee, set
it to `true`.

A host with its own key arrangement names it:

```ruby
config.encrypt_webhook_receipts = true
config.webhook_receipt_encryption_options = { key_provider: MyKeyProvider.new }
# rotation:
config.webhook_receipt_encryption_options = { previous: [ { key_provider: OldProvider.new } ] }
```

### Not encrypted

`instagram_connect_webhook_events.payload`, the permanent replay ledger, holds
each event as JSON in the clear. It did before 0.4 and still does. If that
matters to you, set a retention on the ledger and prune it; the gem does not.

## Media downloads

The URL of an inbound attachment arrives in a webhook. A server that fetches
whatever it is handed can be pointed at its own network. `Media::SafeFetch` is
the one place the gem downloads from such a URL, and it has two layers that are
kept apart on purpose.

### Layer 1: the SSRF guard

Always on. Not configurable. It protects the host's network; it says nothing
about whether the far end is Meta.

- HTTPS on port 443 only.
- No proxy taken from the environment (`http_proxy`, `https_proxy`). A host that
  must egress through a proxy sets `config.media_proxy`. With a proxy, the proxy
  resolves the name, so the address pinning below ends at the proxy.
- The host name is resolved once, and every address it resolves to must be
  public. A name with one public and one internal answer is refused.
- The connection is made to the address that was checked. The host name stays
  the one TLS verifies the certificate against, with peer verification on, so a
  second DNS answer cannot redirect the download and a pinned address serving a
  different site is rejected by TLS.
- Redirects are followed by hand, three at most, and every hop is checked from
  the top.
- The body is counted as it streams and cut off at `media_max_bytes`. A declared
  `Content-Length` over the limit is refused without reading. Ten seconds to
  connect, thirty to read.

**Address policy.** Checked against the IANA IPv4 and IPv6 Special-Purpose
Address Registries on 2026-12-26.

IPv4, refused: 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.31.196.0/24,
192.52.193.0/24, 192.88.99.0/24, 192.168.0.0/16, 192.175.48.0/24, 198.18.0.0/15,
198.51.100.0/24, 203.0.113.0/24, 240.0.0.0/4 (which includes the broadcast
address), and multicast 224.0.0.0/4.

IPv6 is default-deny. Only global unicast, 2000::/3, is allowed, minus the
registry blocks inside it: 2001::/23, 2001:db8::/32, 2002::/16,
2620:4f:8000::/48, 3fff::/20. Everything else is refused without being listed:
loopback, unspecified, IPv4-mapped (::ffff:0:0/96) and IPv4-compatible
addresses, NAT64 (64:ff9b::/96, 64:ff9b:1::/48), discard-only, SRv6 (5f00::/16),
unique-local, link-local, site-local and multicast. A block IANA assigns outside
global unicast later is refused the same way.

An IPv4-mapped IPv6 address is refused even when the IPv4 address inside it is
public. Nothing genuine answers with one.

### Layer 2: trusted hosts

`config.media_allowed_hosts` is a list of host names; a download is allowed from
a listed name and its subdomains. It is empty by default, which means no such
restriction.

It is off by default because a wrong list destroys data: Instagram's media
links expire and cannot be requested again, so a file from an unlisted host is
recorded as unavailable for good. Find out which hosts your account receives
from before setting it; [PRODUCTION_OPERATIONS.md](PRODUCTION_OPERATIONS.md)
has the query.

### Tokens

A media download carries no credentials. `Client#fetch_media_binary` attaches
the account's bearer token only when the URL is on that account's own Graph
host; on a redirect to another host the token is dropped.

## OAuth

- The state is 16 random bytes, kept in the session, compared in constant time,
  rejected when blank, good for ten minutes, and removed from the session before
  anything else happens in the callback. A failed exchange cannot be repeated
  with it.
- Two tabs: the newer one wins. The older one gets "please try connecting
  again".
- The redirect URI is `config.redirect_uri` when set, otherwise the engine's own
  callback URL. Meta requires an exact match.

Limits, not changed here:

- The exchanges with Meta pass the app secret and tokens as query parameters,
  which is Meta's documented wire format. The gem does not log them.
- The callback's `code` parameter is not filtered from the host's request log.
  It is single-use and short-lived. Add it to `filter_parameters` if you want it
  gone.

## Logs

The gem never writes a token, the app secret or a media URL to a log. Three
places where message text could reach one were closed in 0.4: the webhook's
request parameters, `IngestJob`'s arguments, and the error stored for a failed
receipt, which is the exception's class and never its message.

Two places still log an exception's own message: a handler that fails on an
event (also stored on the event row, truncated to 1000 characters), and a host
callback that raises. Those messages usually name a class or a constraint, but
they say whatever the exception says, and a database error can quote a row.
