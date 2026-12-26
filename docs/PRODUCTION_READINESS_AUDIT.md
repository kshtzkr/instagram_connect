# Production readiness audit

An audit of 0.3.18 and what 0.4.0 does about each finding. Made by reading
every controller, job, model, migration, handler and the Graph client, and by
writing a failing spec for a defect before fixing it.

Severity: **P0** loses or exposes customer data, or sends a customer the wrong
thing. **P1** breaks under failure or concurrency. **P2** hardening. **P3**
housekeeping.

Status is one of:

- **Fixed**: the defect is gone in a default install.
- **Mitigation, off by default**: the gem can prevent it; the host has to turn
  that on.
- **Recovery operation**: handled by a job the host has to run.
- **Outstanding**: not addressed in 0.4.0. Listed with the reason.

Nothing here is marked fixed because a class exists. Each fixed finding names
the spec that failed before the fix.

## Fixed

### F-01 · P0 · A webhook was acknowledged before it was stored

- **Where:** `WebhooksController#receive`, `IngestJob#perform`.
- **Reproduce:** deliver a signed webhook, then lose the job before it runs
  (a queue that drops work on restart, a worker killed before its first write).
  The endpoint has already answered 200.
- **Impact:** the event is gone. Meta does not re-send a delivery it was told
  arrived.
- **Fix:** the verified body is written to `instagram_connect_webhook_receipts`
  inside the request; the job carries only the receipt's id; `ReplayEventsJob`
  recovers a receipt whose job never finished. A receipt is deleted only after
  its events are on the ledger.
- **Spec:** `spec/durable_webhook_spec.rb`, `spec/webhook_receipt_spec.rb`,
  `spec/concurrency_spec.rb`.

### F-02 · P0 · One event the ledger could not store stopped the rest of the delivery

- **Where:** `Ingest::Dispatcher#process_entry`.
- **Reproduce:** a delivery whose first change has no `field`, followed by a
  valid comment. `WebhookEvent.claim` raises on the first and the comment is
  never banked.
- **Impact:** every event after a malformed one is lost.
- **Fix:** the dispatcher finishes the walk and raises afterwards, so the rest
  are processed and the receipt is kept.
- **Spec:** `spec/ingest/poison_event_spec.rb`.

### F-04 · P0 · A network error left a message `sending` for ever

- **Where:** `SendMessageJob#deliver`.
- **Reproduce:** stub the Send API to raise `Net::ReadTimeout`. The exception
  leaves `perform` and the row stays `sending`.
- **Impact:** a bubble that never resolves, with nothing to retry.
- **Fix:** a connection that was never opened fails the message as
  `network_error`; anything after the request left fails it as `stalled`. No
  automatic resend in either case.
- **Spec:** `spec/outbound_reconciliation_spec.rb`.

### F-05 · P0 · Replies that take more than one send showed as several bubbles

- **Where:** `SendMessageJob#deliver`, `Ingest::Handlers::Messages#existing_message`.
- **Reproduce:** send a photo with a caption, or a reply over 1000 bytes. Only
  the first Meta id is stored; the echo of each later send matches nothing and
  is saved as a new outbound message. Measured: 2 bubbles for a captioned photo,
  3 for a three-part reply.
- **Impact:** the thread shows messages that were never separately sent.
- **Fix:** every send is recorded in `instagram_connect_message_sends` with its
  own Meta id, and an echo carrying one of those ids confirms the original.
- **Spec:** `spec/outbound_reconciliation_spec.rb`.

### F-06 · P0 · An echo that arrived before the HTTP answer stranded the message

- **Where:** `SendMessageJob#deliver`.
- **Reproduce:** ingest the echo while the send call is still in flight. The
  echo is saved as its own message holding the Meta id; the job's write of the
  same id then violates the unique index, raises, and leaves the row `sending`.
- **Impact:** a delivered message stuck as sending, which a sweeper later marks
  failed, inviting a duplicate send.
- **Fix:** the in-flight send is recorded before the call, so the echo is
  matched to it. Where an echo still takes the id first, the message is
  completed without it.
- **Spec:** `spec/outbound_reconciliation_spec.rb`, "an echo that beats the HTTP answer".

### F-07 · P0 · A delivered message whose answer was lost looked failed

- **Where:** `SendMessageJob`, `Ingest::Handlers::Messages`.
- **Reproduce:** Meta delivers, the response times out, the echo arrives.
- **Impact:** the echo became a second bubble and the original invited a retry
  of something the customer already had.
- **Fix:** an echo is matched to a send whose outcome is unknown only when
  exactly one fits on account, conversation, Meta's own timestamp and exact
  text. A message whose every send is confirmed becomes `sent`. Two that fit is
  left unresolved.
- **Spec:** `spec/outbound_reconciliation_spec.rb`, including the eight cases an
  echo must never be matched to.
- **Limit:** see O-11.

### F-09 · P0 · Inbound media was fetched from any URL

- **Where:** `FetchMediaJob#fetch_into`.
- **Reproduce:** an attachment URL of `http://169.254.169.254/…`, or one that
  redirects there. `HTTParty.get(url, follow_redirects: true)` fetched it, and
  held the whole body in memory before looking at its size.
- **Impact:** server-side request forgery against the host's own network, and
  unbounded memory.
- **Fix:** `Media::SafeFetch`. See
  [SECURITY_HARDENING.md](SECURITY_HARDENING.md#media-downloads).
- **Spec:** `spec/safe_fetch_spec.rb` (111 examples, one per IANA registry
  block), `spec/media_guard_spec.rb`. Also run once against real hosts; see the
  release report.

### F-10 · P0 · The account's bearer token was sent to whatever URL was given

- **Where:** `Client#fetch_media_binary`.
- **Reproduce:** call it with a URL on any host; the request carries
  `Authorization: Bearer <token>`.
- **Impact:** token disclosure to a third party.
- **Fix:** the token is attached only when the URL is on the account's own
  Graph host, and dropped on a redirect elsewhere. No caller in the gem used
  this method.
- **Spec:** `spec/media_guard_spec.rb`.

### F-12 · P1 · The OAuth state could be bypassed, reused, and never expired

- **Where:** `OauthController#callback`.
- **Reproduce:** request the callback with a `code` and no `state` in a session
  that never started a flow. `"" == ""`, and the code is exchanged.
- **Impact:** a forged callback could link an attacker's Instagram account.
- **Fix:** blank rejected, constant-time compare, removed from the session
  before the exchange whatever the outcome, ten-minute life.
- **Spec:** `spec/requests/oauth_state_spec.rb`.

### F-13 · P1 · Replay never told the host about what it recovered

- **Where:** `ReplayEventsJob#replay`.
- **Reproduce:** an event fails, then succeeds on replay. `on_message` is never
  called.
- **Impact:** a recovered message is stored but invisible to the host's
  automations.
- **Fix:** replay fires the callback for an event under 24 hours old whose row
  it created.
- **Spec:** `spec/replay_recovery_spec.rb`.

### F-14 · P1 · Rows that could never be replayed blocked the ones that could

- **Where:** `ReplayEventsJob#perform`.
- **Reproduce:** bank a row for a field with no handler, then a failed message
  event, and run with `limit: 1`. The unprocessable row is taken; the message
  is not.
- **Impact:** with enough such rows in front, failed events are never retried.
- **Fix:** only rows with a handler and an existing account are selected,
  least-attempted first.
- **Spec:** `spec/replay_recovery_spec.rb`.

### F-15 · P1 · Two runners could work on one event

- **Where:** `ReplayEventsJob`, `Ingest::Dispatcher`.
- **Reproduce:** four threads running `ReplayEventsJob` on one failed event, on
  Postgres. The handler ran up to three times. A first attempt at a fix, a
  compare-and-set on the attempt count, was shown by the same spec not to work:
  a runner that reads the row after another has counted takes it again.
- **Impact:** repeated work, and a callback that could be missed.
- **Fix:** an event carries `claimed_at`, taken with a conditional `UPDATE` and
  released when the event is marked. `mark_processed!` is itself conditional and
  only its winner fires the callback.
- **Spec:** `spec/concurrency_spec.rb` (passed 15 runs in a row on Postgres),
  `spec/replay_recovery_spec.rb`.

### F-16 · P1 · A comment could move between connected accounts

- **Where:** `Comment.record`.
- **Reproduce:** record comment `c_1` for account A, then for account B. The
  lookup was by `comment_id` alone and then reassigned `account`, so A's row
  became B's.
- **Impact:** one account's comment, and its moderation state, handed to another.
- **Fix:** lookup and validation scoped to the account, matching the unique
  index; a concurrent insert is re-found.
- **Spec:** `spec/account_scoped_lookups_spec.rb`.

### F-17 · P1 · A reaction could attach to another account's message

- **Where:** `Ingest::Handlers::MessageReactions#message`.
- **Fix:** the lookup is scoped to the account.
- **Spec:** `spec/account_scoped_lookups_spec.rb`.

### F-18 · P1 · The migrations did not load on Rails 7.1 or 7.2

- **Where:** two migrations inheriting `ActiveRecord::Migration[8.0]`.
- **Reproduce:** run the suite on Rails 7.1 or 7.2:
  `Unknown migration version "8.0"`. Nothing loads.
- **Impact:** the gemspec allows Rails 7.1 and up, and the gem could not be
  installed on two of the four minors that covers.
- **Fix:** the tag is `[7.1]`. The statements are unchanged; the schema on
  Rails 8 was checked to be identical.
- **Spec:** the suite itself, now run on every supported Rails in CI.

### F-19 · P1 · Every Graph call raised with json 3

- **Where:** `Client#parse`, `AccountReadinessJob#parse`.
- **Reproduce:** resolve dependencies fresh (json 3.x, httparty 0.24.x).
  128 of 528 examples fail with `unknown keyword: quirks_mode`.
- **Impact:** a host that updates json loses every Graph call.
- **Fix:** the body is parsed directly.
- **Spec:** `spec/json_parsing_spec.rb`; the fresh-resolve run.

### F-20 · P1 · The webhook endpoint read a body of any size

- **Where:** `WebhooksController`. Rails reads the whole body to log a request's
  parameters, before the action runs.
- **Fix:** at most `webhook_max_bytes + 1` bytes are read from the stream, before
  that happens. Chunked requests are covered because the limit is on bytes read.
- **Spec:** `spec/requests/webhook_limits_spec.rb`.

### F-21 · P1 · Customer message text in the request log

- **Where:** the webhook's request parameters.
- **Reproduce:** deliver a message; the `start_processing` log payload contains
  its text.
- **Fix:** `entry` is filtered for this controller's requests.
- **Spec:** `spec/requests/webhook_limits_spec.rb`, "the request log".

### F-22 · P1 · Customer message text in job arguments

- **Where:** `IngestJob.perform_later(payload)`: in the queue's job rows and in
  Active Job's "Enqueued … with arguments" line.
- **Fix:** the argument is a receipt id. `log_arguments` is off for jobs still
  queued in the old shape.
- **Spec:** `spec/durable_webhook_spec.rb`.

### F-11 · P1 · A storage failure left an attachment pending for ever

- **Where:** `FetchMediaJob#fetch_into`.
- **Fix:** any error that is not a transport error marks it `unavailable`.
- **Spec:** `spec/media_guard_spec.rb`.

### F-26 · P1 · Two runners finishing one event could both fire the callback

- **Fix:** covered by F-15.

### F-23 · P2 · The verify token was compared with `==`

- **Fix:** constant-time comparison. `spec/requests/webhook_limits_spec.rb`.

### F-24 · P2 · Every job was pinned to a queue called `default`

- **Impact:** a host whose workers do not serve that queue could not run them.
- **Fix:** `config.queue_name`, default `:default`. `spec/queue_name_spec.rb`.

### F-25 · P2 · Media downloads used proxies named in the environment

- **Fix:** they no longer do; `config.media_proxy` names one explicitly.
  `spec/safe_fetch_spec.rb`.

## Mitigation, off by default

### F-03 · P0 · The engine's screens are not scoped to an operator's accounts

- **Where:** `ConversationsController`, `MessagesController`,
  `CommentsController`, `PostsController`.
- **Reproduce:** connect two accounts. Any signed-in operator can open, reply
  to, moderate and publish for either, by id.
- **Mitigation:** `config.account_scope`. With it set, a foreign id is a 404 and
  nothing is sent to Meta.
- **Status:** **not fixed in a default install.** With `account_scope` unset the
  behaviour is exactly what it was. Making it mandatory would break every host
  that has one account or scopes access some other way. `Doctor.production`
  warns while it is unset.
- **Spec:** `spec/requests/account_scope_spec.rb` covers both: unset, where the
  cross-account access succeeds and is pinned as such, and set.
- **Not covered even when set:** a host's own controllers; who may connect an
  account through OAuth.

### F-27 · P1 · The engine's screens have no authentication of their own

- **Mitigation:** `config.require_authentication = true` answers 403 when no
  `authenticate_with` hook is set.
- **Status:** off by default. A host may authenticate in its parent controller,
  and the gem cannot tell whether it does.

### F-28 · P2 · A stored webhook may be unencrypted

- **Status:** encrypted when the host has Active Record Encryption configured,
  which is the case for any host using the default `encrypt_tokens`. A host with
  no keys stores it in the clear, with a warning at boot. Setting
  `encrypt_webhook_receipts = true` makes encryption required.

## Recovery operation

### F-08 · P0 · A worker that dies mid-send leaves the message `sending`

- **Status:** `StaleSendsJob` marks it `failed` / `stalled` after ten minutes
  without progress. **Nothing in the gem schedules it.** In a host that does not
  run it, such a message stays `sending`. It never resends.
- **Spec:** `spec/stale_sends_job_spec.rb`.

### F-01 (recovery half)

- A webhook whose job is lost is recovered by `ReplayEventsJob`. **Nothing in
  the gem schedules it.** In a host that does not run it, the receipt waits.
  `InstagramConnect.recovery_status` shows how many are waiting.

## Outstanding

| Id | Sev | Finding | Why it is not in 0.4.0 |
|---|---|---|---|
| O-01 | P1 | The default `graph_version` is `v21.0`. Meta's versions page (read 2026-12-26) gives its expiry as **21 January 2027**. | Changing a default is a behaviour change for every host. Set `config.graph_version` yourself. A new default needs a release decision. |
| O-02 | P1 | Host callbacks are at-most-once. A callback that raises, or a worker that dies before firing it, loses the trigger. | A durable outbox with retries would make callbacks at-least-once, and a host whose callback sends a message would then send it twice. Not safe to change without each host opting in. |
| O-03 | P1 | No foreign keys between the gem's tables. | Adding them to a live database can fail a deploy on an orphan row, and changes how deletes behave in a host's own tests. |
| O-04 | P1 | With `account_scope` set, any operator who reaches `/oauth/start` can still connect or reconnect any account. | The account is known only after the exchange with Meta. Gate the OAuth routes in the host. |
| O-05 | P2 | `instagram_connect_webhook_events.payload` is stored unencrypted. | It is a JSON column that hosts query; encrypting it is a data migration and a breaking change for anything reading it. |
| O-06 | P2 | The webhook endpoint rate-limits at 300 requests a minute per IP, signed traffic included. | Whether Meta's delivery pattern can exceed that from one address could not be confirmed. Skipping the limit for verified signatures is the likely fix. |
| O-07 | P2 | `RateLimiter` exists but is not called by the send path. | Wiring it in changes when messages are sent and needs live traffic to tune. |
| O-08 | P2 | The trusted-host list for media is empty by default. | A wrong list makes real customer files permanently unavailable. Needs the hosts an account actually receives from. |
| O-09 | P2 | The engine's thread view loads every message in the thread. | Paging it is a view change. |
| O-10 | P2 | Publishing is not idempotent: a double submit publishes twice. With several accounts in scope, the engine publishes from the first. | Needs a schema and interface decision. |
| O-11 | P2 | A reply of several parts that stalls midway leaves the remaining parts unsent until an operator retries. | Sending them automatically would be an automatic send after an unknown outcome. |
| O-12 | P2 | The reaction count on a message counts by Meta id across accounts, and the webhook dedupe index is not scoped to an account. | Only matters when two connected accounts react to each other's messages. |
| O-13 | P2 | `FetchMediaJob` holds a row lock for the length of the download. | Correct, but ties up a connection. Not a defect under normal load. |
| O-14 | P2 | A transport error in `UploadAttachmentJob` fails the job and leaves the message `pending`. | An upload is not a send, so retrying it is safe; it was left as it is. |
| O-15 | P3 | An event that arrives before its account is connected stays `unhandled`. | An existing spec pins that behaviour. |
| O-16 | P3 | An event that can never succeed is retried on every replay run, at the back of the line. | A cap would strand events already past it at upgrade. |
| O-17 | P3 | No error classification on `Result`, no instrumentation events, no health endpoint, no structured logs. | Features rather than defects. `recovery_status` and `Doctor.production` are what 0.4.0 offers. |
| O-18 | P3 | The OAuth `code` parameter is not filtered from the host's request log. | Filtering a parameter named `code` would filter it across the whole host. |
| O-19 | P3 | No new status values (`partially_sent`, `delivery_unknown`, `cancelled`), and no separate queues per workload. | Hosts branch on the five existing statuses, and a new queue name never runs on a host that serves a fixed list. The finer state is in `failure_reason` and the send rows. |

## Meta platform facts

Checked against Meta's developer documentation on 2026-12-26.

| Fact the gem relies on | Result |
|---|---|
| Instagram Login scopes: `instagram_business_basic`, `_manage_messages`, `_manage_comments`, `_content_publish` | Verified |
| Instagram Login long-lived token lasts 60 days and can be refreshed once it is 24 hours old and not expired | Verified |
| Standard messaging window of 24 hours; human agent tag extends to 7 days | Verified |
| No idempotency key is documented for the Send API | Verified: none on the messaging page |
| Professional accounts only (business or creator) | Verified |
| Advanced Access needs App Review and Business Verification | Verified |
| `v21.0` exists; expires 21 January 2027; newest listed is `v26.0` | Verified. See O-01 |
| Publishing limit | **Conflict in Meta's own page:** 100 posts per 24 hours in one section, 50 in another. The engine shows the usage Meta reports and assumes neither |
| Facebook Login permissions `pages_manage_metadata` and `pages_messaging` | **Unverified**: not named on the pages read. Required in practice to subscribe a Page |
| Webhook fields `message_echoes`, `message_reactions`, `messaging_handover`, `live_comments`, `mentions`, `story_insights`, `standby` | **Unverified**: the webhooks page defers to a field list that was not read |
| An app must be published, and its Page subscribed, to receive webhooks | **Unverified** on the pages read |
| How often and for how long Meta retries a failed webhook | **Unverified**. The page says only to answer promptly |

A request that succeeds against a stub proves nothing about Meta. Nothing in
this audit claims a feature works against the live platform.
