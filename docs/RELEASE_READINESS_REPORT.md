# Release readiness report: 0.4.0

What was found, what was changed, what was run, and what the result was. Every
number here came from a command that was run; anything not run says so.

## Verdict

**Ready to release as 0.4.0. Not "production-ready" as an unqualified claim.**

The defects that lost webhooks, duplicated or stranded outbound messages, and
let a media URL reach the host's own network are fixed and tested. But a
default install still leaves four things to the host, and the gem cannot make
them true on its own:

1. The recovery jobs have to be scheduled. Until `ReplayEventsJob` runs, a
   webhook whose job was lost waits; until `StaleSendsJob` runs, a message whose
   worker died stays `sending`.
2. Isolation between connected accounts is off until `account_scope` is set.
3. Authentication of the engine's screens is the host's.
4. `config.graph_version` has to be set: the default, `v21.0`, expires on
   21 January 2027.

A host that does those four, and reads the limits below, can take real
customers on it.

## Release acceptance criteria

| Criterion | Result |
|---|---|
| Webhook receipt is durable before HTTP acknowledgement | Met |
| Queue outages cannot permanently lose acknowledged webhook events | Met where the host schedules `ReplayEventsJob` |
| Duplicate webhooks cannot duplicate domain records | Met (unique indexes; threaded spec) |
| Failed and unknown events can be inspected and replayed safely | Met |
| Authentication fails closed | **Not by default.** Opt-in through `require_authentication` |
| Cross-account authorization tests pass | Pass **with `account_scope` configured**. A default install is not isolated |
| Outbound messages cannot remain stuck indefinitely | Met for network errors. For a dead worker, met where the host schedules `StaleSendsJob` |
| Ambiguous message delivery is reconciled without blind retries | Met, within the limits in the architecture document |
| Concurrent workers cannot send the same logical operation unintentionally | Met (threaded spec) |
| OAuth state is secure and one-time | Met |
| Tokens are encrypted and rotation is documented | Met |
| Token revocation is detectable | Partly: the readiness job records Meta's refusal on the account. No dedicated flag |
| Media fetching is protected against SSRF | Met |
| Media downloads have strict resource limits | Met |
| Graph API retries are bounded and error-aware | **Not built.** The client does not retry |
| Database constraints protect critical invariants | Partly: unique indexes yes, foreign keys no |
| PostgreSQL concurrency tests pass | Met |
| Every important background job has a recovery strategy | Met for ingest and send; sync jobs rely on their schedule |
| Sensitive information is absent from logs | Met for tokens, secrets and media URLs. Message text removed from three places; an exception's own message is still logged |
| Health checks and actionable alerts exist | Partly: `recovery_status` and `Doctor.production`. No endpoint, no alerting |
| Existing functionality remains compatible or has documented migration steps | Met: see "Compatibility" |
| CI passes | Met: 18 of 18 jobs |
| Production upgrade documentation is complete | Met |

## What was found and what was done

28 findings: 24 fixed, 3 with a mitigation that is off by default, and 1 handled
by a recovery job the host runs. A further 19 items are listed as outstanding. The full list,
with how to reproduce each, is in
[PRODUCTION_READINESS_AUDIT.md](PRODUCTION_READINESS_AUDIT.md).

Security defects resolved: server-side request forgery through inbound media
URLs (F-09); the bearer token sent to arbitrary hosts (F-10); the OAuth state
bypass (F-12); customer message text in request logs and job arguments (F-21,
F-22); an unbounded webhook body (F-20); cross-account moves of comments and
reactions (F-16, F-17).

## What changed

| | |
|---|---|
| Gem code (`app`, `lib`, `db`) | 995 lines added, 108 removed, 44 files. 593 of the added lines are code, the rest comments and blank lines |
| Specs | 2,841 lines added in 17 new files. No existing spec file was edited |
| Test plumbing | `spec/spec_helper.rb` (stand-in DNS), `spec/rails_helper.rb` (clear two new tables) |
| New files | `webhook_receipt.rb`, `message_send.rb`, `stale_sends_job.rb`, `media/safe_fetch.rb`, `receipt_encryption.rb`, three migrations |
| Dependencies | None added. The new code uses the standard library (`net/http`, `resolv`, `ipaddr`, `openssl`) |

The plan for this release estimated about 430 lines of code and promised no
change to any existing table. It came to 593, and one nullable column,
`claimed_at`, was added to `instagram_connect_webhook_events`. The column was
added because a threaded spec showed that the planned claim, a compare-and-set
on the attempt count, did not keep two replay runs apart.

### Migrations

| Migration | Does |
|---|---|
| `20261226172919_create_instagram_connect_webhook_receipts` | New table |
| `20261226174009_create_instagram_connect_message_sends` | New table |
| `20261226175406_add_claimed_at_to_instagram_connect_webhook_events` | One nullable column |

Two existing migrations changed their version tag from `[8.0]` to `[7.1]`; their
statements did not change.

## What was run

### The gem's suite

| Run | Result |
|---|---|
| Before any change: SQLite, original lockfile | 528 examples, 0 failures, 100% line and branch |
| Before any change: SQLite, fresh dependency resolve | 528 examples, **128 failures** |
| The 56 spec files that existed before, unmodified, against this branch: SQLite | 528 examples, 0 failures |
| The same, Postgres | 528 examples, 0 failures |
| Whole suite, fresh resolve (Rails 8.1.4.1, json 3.2.0, httparty 0.24.2), SQLite | 876 examples, 0 failures, 9 pending, 100% line (2117/2117) and branch (544/544) |
| Whole suite, fresh resolve, Postgres | 876 examples, 0 failures, 100% line and branch |
| rubocop | 108 files, no offenses |

The 9 pending on SQLite are the examples that need a database shared between
connections: the eight threaded ones and the async-adapter one. They run on
Postgres.

### Concurrency, on Postgres, with real threads

`spec/concurrency_spec.rb`: two workers on one message; eight claimants on one
receipt; a receipt's job racing three recovery runs; one webhook delivered four
times at once; four overlapping replay runs on one event; four upserts of one
comment; one echo ingested four times at once; four overlapping stale-send
runs. 8 examples, 0 failures, 20 runs in a row locally and twice in CI.

The first version of the replay claim failed this spec on its first run, which
is how the defect described under F-15 was found.

### Rails and Ruby

Locally, on Ruby 4.0.0, the whole suite:

| Rails | SQLite | Postgres |
|---|---|---|
| 7.1.6 | 876 examples, 0 failures, 100% | 876 examples, 0 failures, 100% |
| 7.2.3 | 876 examples, 0 failures, 100% | 876 examples, 0 failures, 100% |
| 8.0.5.1 | 876 examples, 0 failures, 100% | 876 examples, 0 failures, 100% |
| 8.1.4.1 | 876 examples, 0 failures, 100% | 876 examples, 0 failures, 100% |

Before the migration tag fix, Rails 7.1 and 7.2 loaded nothing: 0 examples.

Ruby 3.1 to 3.4 are not installed on the machine this was built on. They run in
CI; see below.

Rails before 8.1 was run with json below 3. Those Rails versions do not work on
json 3 at all, with or without this gem.

### Migrations

Run on scratch Postgres and SQLite databases:

| Case | Result, both adapters |
|---|---|
| Fresh install | 23 migrations, 14 tables |
| A database built from 0.3.18's migrations, with rows in five tables, then upgraded | 3 migrations applied; 0 schema lines removed; rows unchanged |
| Upgraded schema compared with a fresh install | Identical |
| Second run | No-op |

### The package, in an application with no connection to any other

`gem build` succeeded. The package holds 129 files; every file under `app`,
`bin`, `config`, `db` and `lib` is in it.

A new Rails 8.1.4.1 application was created with `rails new`, and the unpacked
package installed into it:

| Check | Result |
|---|---|
| `rails generate instagram_connect:install` | Initializer written, engine mounted |
| `db:prepare` | 23 migrations through the engine's appended paths, 14 tables |
| Second `db:migrate` | Nothing to do |
| Verify handshake | 200 with the right token, 403 with the wrong one |
| No encryption keys configured: saving an account token | Refused (`Configuration` error) |
| No encryption keys configured: signed webhook | 200, stored, with the "stored unencrypted" warning logged at boot |
| Keys configured: token and stored webhook | Both encrypted in the column |
| Unsigned webhook / oversized webhook | 401 / 413 |
| Signed webhook on the async adapter | Receipt removed, message stored |
| The same webhook again | Still one message |
| Engine inbox, thread and comments screens | 200 |
| `require_authentication` with no hook | 403 |
| An overdue receipt, then `ReplayEventsJob.perform_now` | Recovered |
| Solid Queue, with its tables missing | Webhook answered 200, receipt kept, "stored but not enqueued" logged |
| Solid Queue, real worker | Job row carried `{"receipt_id" => 10}` and no message text; receipt removed, message stored |
| `config.queue_name = :instagram` | Job enqueued on `instagram` |
| `bundle exec instagram_connect doctor` | Prints the checks |
| `instagram_connect:install:migrations` (the copy path) | Copies all 23 with new timestamps; `db:migrate` then runs them again as no-ops. Redundant, harmless, unchanged |

A second new application was installed on the released 0.3.18 (20 migrations,
12 tables), given rows, and then switched to the 0.4.0 package: exactly the
three new migrations ran; the token still decrypted; messages, the failed event
and the comment were unchanged; a new webhook was accepted; and a job in the
0.3 argument shape still ran.

### Active Job adapters

| Adapter | Where | Result |
|---|---|---|
| test | gem suite | Pass |
| inline | gem suite | Pass |
| async | gem suite, Postgres | Pass |
| Solid Queue 1.4.0 | new application, real worker | Pass |
| Sidekiq, GoodJob, Resque | | **Not executed** |

The gem uses only the Active Job API, and its job arguments are integers,
strings and one hash, so there is no reason to expect an adapter to differ.
That is an argument, not a test.

### The media guard on a real network

WebMock cannot show that pinning an address and verifying a certificate work
together on a real socket, so `Media::SafeFetch` was run once by hand:

| Check | Result |
|---|---|
| A real HTTPS download, connection pinned to the resolved address | 200, 2,478 bytes |
| A real redirect | Followed |
| A size limit below the file's size | Cut off |
| A real name made to resolve to loopback | Refused |
| A name pinned to another site's address | Refused by TLS: `certificate verify failed (hostname mismatch)` |

The last shows both that the connection goes where it was pinned and that the
host name is still what the certificate is checked against.

### A production host application

The suite of one production host application was run in a throwaway checkout,
on its own test database.

| Run | Result |
|---|---|
| Its whole suite on the released 0.3.18 | 15,628 examples, 0 failures, 8 pending |
| Its 93 spec files that touch Instagram, on this branch | 1,656 examples, 0 failures |
| Its whole suite on this branch | 15,628 examples, 0 failures, 8 pending: the same as on 0.3.18 |
| Its database after migrating on this branch | 0 columns removed or changed; 21 added: two new tables and `claimed_at` |

Nothing was committed there.

### CI

GitHub Actions, run 51992323696 on commit `1716127`: all 18 jobs passed.

| Job | Result |
|---|---|
| lint | No offenses |
| package | 135 files packaged; every file under `app`, `bin`, `config`, `db` and `lib` included |
| Ruby 3.1 with Rails 7.1, 7.2 | 876 examples, 0 failures, 9 pending, each |
| Ruby 3.2 with Rails 7.1, 7.2, 8.0, 8.1 | 876 examples, 0 failures, 9 pending, each |
| Ruby 3.3 with Rails 7.1, 7.2, 8.0, 8.1 | 876 examples, 0 failures, 9 pending, each |
| Ruby 3.4 with Rails 7.2, 8.0, 8.1 | 876 examples, 0 failures, 9 pending, each |
| Ruby 4.0 with Rails 8.1 | 876 examples, 0 failures, 9 pending |
| Postgres: Ruby 3.1 with Rails 7.1 | 876 examples, 0 failures |
| Postgres: Ruby 3.4 with Rails 8.1 | 876 examples, 0 failures |

Every job enforces 100% line and branch coverage per file. The two Postgres
jobs are where the threaded specs run.

The first run of this matrix had three red jobs, all on Ruby 3.1. Every example
passed there; the coverage gate did not. Ruby 3.1 resolves SimpleCov 0.22, which
does not know the `simplecov:disable` comment the gem already used around two
blocks it excludes on purpose (the railtie fallback and the `rate_limit`
guard), so it counted them. The older `:nocov:` marker was added beside the new
one, comments only, and the result was reproduced locally on SimpleCov 0.22
before and after. Ruby 3.1 had not been in the matrix before this release.

### Not run

- No request was made to Meta. Every Graph call in the suite is stubbed.
- No production data was used.
- No browser pass: no view, stylesheet or layout changed, and the engine's
  screens are covered by request specs.
- Ruby 3.1 to 3.4 locally; they ran in CI. Sidekiq, GoodJob and Resque
  anywhere.

## Limits that remain

In order of how much they matter.

1. **Callbacks are at-most-once.** A callback that raises, or a worker that dies
   before firing it, loses the trigger. The row is always stored.
2. **Recovery is the host's to schedule.** The gem ships the jobs and no
   scheduler.
3. **Accounts are not isolated from each other by default.**
4. **The default Graph version expires on 21 January 2027.**
5. **An ambiguous echo is left unresolved.** Two identical messages sent within
   the same window cannot be told apart, so neither is confirmed.
6. **A multi-part reply that stalls midway** waits for an operator.
7. **The replay ledger's payloads are not encrypted.**
8. **No foreign keys.**
9. **No retries in the Graph client, no wiring of the rate limiter into sends.**

## Operational requirements

- Schedule `ReplayEventsJob` every 5 minutes and `StaleSendsJob` every 10.
- Watch `InstagramConnect.recovery_status`.
- Set `graph_version`, and `account_scope` if more than one account is
  connected.
- Configure Active Record Encryption. Set `encrypt_webhook_receipts = true` if
  you want it required rather than best-effort.
- If servers reach the internet only through a proxy, set `media_proxy`.
- On Rails before 8.1, hold `json` below 3.

## Rollback

Pin the previous version of the gem and deploy. Nothing needs undoing in the
database: the two new tables and the new column are ignored by 0.3.x. A webhook
that arrived on 0.4 and is still waiting in `instagram_connect_webhook_receipts`
at that moment is not processed by 0.3; run `ReplayEventsJob` before rolling
back, or accept that those are lost.
