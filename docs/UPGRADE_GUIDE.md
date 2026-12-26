# Upgrading to 0.4.0

From any 0.3.x. No setting changes its default, no public class, job, route or
method is renamed, and the five message statuses are the same. A host that
changes nothing keeps working. This lists what is different underneath and what
you should do about it.

## Steps

1. Bump the gem and run `bin/rails db:migrate`. Three migrations run. Commit the
   schema change they make.
2. Schedule `InstagramConnect::ReplayEventsJob` every 5 minutes and
   `InstagramConnect::StaleSendsJob` every 10. See
   [PRODUCTION_OPERATIONS.md](PRODUCTION_OPERATIONS.md#the-scheduling-contract).
   If you already run `ReplayEventsJob` less often, shorten it: it is now what
   recovers a lost webhook.
3. Run `InstagramConnect::Doctor.production` in a console and read it.
4. Decide on `account_scope` if more than one Instagram account is connected,
   and on `encrypt_webhook_receipts` if you want encryption required rather than
   best-effort. See [SECURITY_HARDENING.md](SECURITY_HARDENING.md).

## Migrations

| Migration | Does |
|---|---|
| `CreateInstagramConnectWebhookReceipts` | New table |
| `CreateInstagramConnectMessageSends` | New table |
| `AddClaimedAtToInstagramConnectWebhookEvents` | One nullable column on an existing table |

Nothing is dropped, renamed or rewritten, and no constraint is added to a table
that already exists. Each statement is guarded with `if_not_exists`, so running
them twice is harmless. Existing rows are untouched; on an old event
`claimed_at` is null, which means "not held by anyone".

Two older migrations changed their version tag from `Migration[8.0]` to
`[7.1]`. Their statements are the same and a database that has run them is not
affected. The old tag made them fail to load on Rails 7.1 and 7.2.

To roll back, pin the previous version of the gem. The two new tables and the
new column can stay; 0.3.x ignores them.

## Deploying without downtime

Both directions are safe while old and new processes share one queue:

- A 0.4 worker still runs an `IngestJob` that a 0.3 process enqueued with the
  whole payload.
- A 0.3 worker that picks up an `IngestJob` enqueued by 0.4 finds nothing it
  recognises and does nothing. The webhook is not lost: it is in
  `webhook_receipts`, and the next `ReplayEventsJob` run on a 0.4 process
  handles it.

The cost of the second case is delay. A webhook that reaches an old process
during a rollover waits for the next `ReplayEventsJob` run, which is why step 2
above matters before you deploy rather than after.

## What behaves differently

### Webhooks

- A webhook writes one row before it answers. If the database is unavailable
  the request fails and Meta retries, where before it could answer 200 and lose
  the event later.
- `IngestJob` is enqueued with `{ "receipt_id" => id }`. If your tests assert on
  its arguments, they need updating. Its arguments are no longer logged.
- A body over 10 MB is refused with 413 (`config.webhook_max_bytes`).
- A body that is valid JSON but not an object is refused with 400.
- The `entry` parameter is filtered from the request log for this controller.

### Replay

- `ReplayEventsJob` now fires `on_message`, `on_comment` and `on_postback` for
  an event that only succeeds on replay, if the event is under 24 hours old and
  the replay created its row. **If your callbacks send messages, a scheduled
  replay can now trigger them.** Before, a recovered event never did.
- It also recovers stored webhooks, skips rows it could never process, and takes
  the least-attempted rows first.
- When two runners finish the same event, only one fires the callback.
- Callbacks are at-most-once, as before. This is now written down:
  [PRODUCTION_ARCHITECTURE.md](PRODUCTION_ARCHITECTURE.md#host-callbacks-are-at-most-once).

### Sending

- `SendMessageJob` no longer raises on a network error, so no failed job
  appears in your queue's dashboard for one. The message shows `failed` instead,
  with `failure_reason` `"stalled"` (the outcome is unknown) or
  `"network_error"` (nothing was sent).
- Every call to Meta's Send API writes a row in `instagram_connect_message_sends`.
- An echo of a message this gem sent now confirms that message instead of
  appearing as a second bubble. This affects replies with a photo and a caption,
  replies long enough to be split, and sends whose answer was lost.
- A `stalled` message becomes `sent` on its own when Meta's echo proves it was
  delivered.

If you have your own job that fails messages left in `sending`, it can keep
running beside `StaleSendsJob`; both do the same conditional thing and neither
resends.

### Media

- Downloads refuse plain HTTP, ports other than 443, addresses that are not
  public, more than three redirects, and bodies over `media_max_bytes`. A refused
  download marks the attachment `unavailable` with the reason in `error`.
- Proxies named in the environment are no longer used for media. If your
  servers can only reach the internet through one, set `config.media_proxy`, or
  inbound media will stop arriving.
- Connecting now times out after ten seconds.
- `Client#fetch_media_binary` sends the bearer token only to the Graph host.
- A storage error marks the attachment `unavailable` instead of leaving it
  pending.

- A download that fails for a network reason (a name that does not resolve, a
  TLS error, an unreachable network) is retried three times before the
  attachment is given up. Before, only some network errors were.

### If you call the gem's models directly

- `WebhookEvent#mark_processed!` is now one conditional `UPDATE`. It returns
  `true` only when it moved the event out of a non-processed state, and it no
  longer runs validations or callbacks.
- `WebhookEvent.claim` sets `claimed_at`, and `mark_processed!`,
  `mark_failed!` and `mark_unhandled!` clear it.

### Everything else

- OAuth state is single-use, expires after ten minutes, and is never accepted
  blank. The session key is the same.
- Comments and reactions are looked up within their account.
- A Graph response is parsed as JSON whatever `Content-Type` it declares.

## New settings

All optional. Defaults in brackets.

| Setting | For |
|---|---|
| `account_scope` [unset] | Which accounts the signed-in operator may use |
| `require_authentication` [`false`] | Refuse the engine's screens when no `authenticate_with` is set |
| `queue_name` [`:default`] | The queue the gem's jobs go on |
| `encrypt_webhook_receipts` [unset] | `true` requires encryption, `false` turns it off |
| `webhook_receipt_encryption_options` [`{}`] | Passed to `encrypts`: `key_provider:`, `key:`, `previous:` |
| `webhook_receipt_retention` [30 days, in seconds] | How long an undeliverable webhook is kept |
| `webhook_max_bytes` [10 MB] | Largest webhook body read |
| `media_proxy` [unset] | Proxy for media downloads |
| `media_allowed_hosts` [`[]`] | Hosts media may be downloaded from |

## Rails and Ruby

Tested on Rails 7.1, 7.2, 8.0 and 8.1. Before 0.4 the gem's migrations did not
load on 7.1 or 7.2.

One thing that is not the gem's: Rails before 8.1 does not run on json 3.
Active Support passes `JSON.generate` an option json 3 rejects. If you are on
Rails 7.1, 7.2 or 8.0, hold `json` below 3 until Rails ships a fix.
