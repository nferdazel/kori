# Changelog

All notable changes to this project are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

0.6.0 was the first release deployed to qouver1, on 2026-11-18, behind the Caddy edge that `ops/`
describes. The host records the revision it actually runs in `.deployed_rev`, and that file, not
this one, is the answer to "what is live".

## [Unreleased]

## [0.12.1] - 2026-12-17

### Changed

- **HTTP transport upgraded to `qummy == 0.14.1`** (from `0.10.1`): migrated `apps/api/src/kori.nim` to `defaultServerConfig()` with `installSignalHandlers = false` (preserving Kori's `SIGTERM`/`SIGINT` drain and `SIGHUP` config reload) and `ioThreads = 1` (keeping single-reactor socket semantics without Linux `SO_REUSEPORT`), and updated `.responded` → `.isResponded`. Brings per-connection `maxQueuedBytes` bounding on SSE `writeChunk` streaming, read-drain header memory capping, monotonic shutdown/close deadlines, `EMFILE` accept backoff, and `qippy 0.2.0` compression; raised `kori.nimble` minimum Nim requirement to `>= 2.4.2`.
- **Dependencies & repository cleanup**: bumped `debian:bookworm-slim` base digest (`e67eeea`), `vite` (`8.4.0 → 8.4.2`), and `actions/setup-node` (`7.1.0 → 7.2.0`); pruned obsolete `0.10.x` release/audit reports and unused `dashboard-mockup/` prototype; synced repository docs to the modular `0.12.x` architecture.

### Fixed

- **CI Nimble metadata refresh**: added `nimble refresh` before `nimble install -d -y` in `.github/workflows/ci.yml` so restored `~/.nimble` fallback caches resolve newly bumped pinned packages cleanly.
- **Fresh runtime apt security upgrades in CI**: added `no-cache-filters: runtime` to `Build image for scan` (and removed redundant `cache-from: type=gha` on `Push by digest`) so `apt-get upgrade` in the runtime stage always fetches newly released Debian security patches (including `CVE-2026-150246`) before Trivy scanning.

## [0.12.0] - 2026-12-15

### Security

- **Raw request-target validation (`TR-01`)**: `fromWire` and `routeRequest` validate the raw origin-form request target before routing, rejecting `%`, `//`, `/..`, `\`, control characters, and non-origin forms with `400` so URL normalization cannot bypass route gates.
- **Optional `/v1/*` bearer gate (`AU-01`)**: setting `KORI_API_TOKEN_FILE` enforces fail-closed Bearer authentication on `/v1/chat/completions`, `/v1/models`, and `/v1/systemone` ahead of method checks, complementing edge bearer enforcement.
- **Per-IP authentication rate limiting & constant-time SHA-256 compare (`AU-02`)**: replaced the global login-failure list with a bounded per-client-IP table (`CF-Connecting-IP` / `X-Forwarded-For` when `trust_proxy_headers` is enabled, or peer IP) checked before credential comparison, fixed-32-byte SHA-256 constant-time equality with non-short-circuit dual-token checks, bounded progressive tarpit, and rate-limited `stderr` audit logging without printing tokens or cookies.
- **Session hardening & instant revocation (`AU-04`)**: switched the session cookie to `__Host-kori_admin`, reduced default read session TTL to 7 days (`604800s`), bound both read and write sessions to the active token's SHA-256 digest so file rotation revokes existing cookies immediately, enabled write-token-only deployments, and added `POST /session/logout-all`.
- **Direct security headers & strict CSP (`FE-01`)**: Kori now emits `Content-Security-Policy` (HTML pages), `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`, `Permissions-Policy`, and `Cross-Origin-Opener-Policy: same-origin` directly on responses, and sanitizes upstream `Content-Type` and OAuth `access_token` values against CRLF/control-character injection (`UP-06`).
- **Spend & RPM circuit breaker (`AU-06`)**: added opt-in `guard` config (`max_usd_per_hour`, `max_usd_per_day`, `max_requests_per_minute`) returning `429 budget_exceeded` (`Retry-After: 60`) and exposing `kori_budget_exceeded_total` on `/metrics`.
- **Upstream TLS, framing & runtime hardening (`UP-01`, `UP-05`, `UP-09`, `TR-05`)**: enforced minimum TLS 1.2 fail-closed on upstream sockets, bounded chunk/header/trailer reads and streaming duration/byte ceilings (`timeouts.total_stream_ms`, `timeouts.max_stream_bytes`, `ProxyInFlightCap`), enabled ELF hardening flags in `apps/api/Dockerfile`, replaced `posix.signal` with `sigaction` + `SIGPIPE` ignore, and hardened `writeFileAtomic` (`O_EXCL | O_NOFOLLOW`, `EINTR` retry, parent directory `fsync`).
- **Edge, container & CI supply-chain hardening (`OP-01`..`OP-06`)**: switched `Caddyfile.kori.example` to explicit path allowlists, raw `{http.request.orig_uri}` guard, private `import cf_aop` mTLS, and static-only compression; mounted `/etc/kori-auth:ro,Z` with `MemorySwapMax=0`, `CPUQuota=150%`, and `:rw,Z` logs; gated `image-api` on `image-web`, pinned Cosign certificate identity, added SHA-256 verification for CI downloads, Trivy container CVE scanning, and Dependabot Docker updates.

### Performance

- **Event-driven dispatcher wakeup (`TR-02`)**: replaced 20 ms `sleepAsync` polling in `dispatcherLoop` with a non-blocking OS pipe wakeup using coalesced Dekker atomics.
- **Non-blocking DNS cache & HTTP/1.1 keep-alive pool (`UP-02`, `UP-03`)**: added a 30 s TTL DNS cache backed by 2 background resolver threads (`AF_UNSPEC`) so `dial` never blocks the event loop, plus a bounded per-origin keep-alive socket pool (with strict framing invariants and transparent 1× stale-socket retry) and OpenSSL client TLS session caching.
- **Zero-DOM hot-path JSON scanning & linear log tail (`UP-04`, `UP-07`, `AU-05`)**: replaced DOM `parseJson` in `chatFacts` with an iterative depth-1 scanner, combined multi-key rewrites into a single allocation, added a bounded SSE line-carry buffer for split usage chunks, rewrote `readLogTail` to O(N) backward chunk scanning with an 8 MiB cap, backed `/admin/state` `recent` + `log_file` from memory, and added `stat`-cached token file reads.
- **Dashboard polling & DOM efficiency (`FE-02`, `FE-03`)**: paused background polling while the tab is hidden, reduced `/admin/config` polling to 60 s, skipped redundant `fetchLog` when `state.log_file` is present, and toggled request detail rows in place without rebuilding the table.

### Changed

- **Modular internal layout (`AR-01`..`AR-04`)**: split `apps/api/src/kori.nim` into seven acyclic internal modules under `apps/api/src/korilib/` (`types`, `json_util`, `config`, `log_store`, `router`, `upstream`, `admin`) re-exported from `kori.nim` into the same single binary.
- The HTTP transport moves from qummy 0.9.2 to 0.10.1. Zero breaking API changes: the
  `Request`/`respond` surface, `serverConfig` fields and the `413` framing check kori relies on
  are unchanged. The release adds opt-in middlewares, drain-aware health probes, precompressed
  static assets, `Router.mount`, typed request helpers, and static-file dot-segment hardening;
  kori's own `/healthz`, request log, router and embedded dashboard keep their current behavior,
  so none of those are adopted here.
- qummy is in the nimble registry now, so `kori.nimble` declares it by name
  (`qummy == 0.10.1`) instead of the git URL. The version stays pinned exactly; only the
  requirement form changed.
- Transport metrics (`kori_transport_*`) and rate-limited `ErrorLevel` transport logs are wired into `/metrics` and `stderr`, with `overloadRetryAfter = 5` (`TR-04`).

### Fixed

- Fixed missing `return` after denial in `handleStatic` (`AU-03`), concurrent non-deadlocking shutdown drain with active socket cancellation (`TR-03`), SystemOne `probeInFlight` latch and 429 passthrough (`UP-08`), `reloadConfig` `configModifiedAt`/`keyCooling` refresh and `jsonFloat6` non-finite handling (`AU-07`), dashboard `skipped` leg state & reason filters (`FE-04`), and `deploy-vps.sh` `OPS_ONLY` edge sync + `smoke.sh` 0-byte log check (`OP-05`, `OP-06`).
- Expanded acceptance & unit regression coverage (`a16`, `a24`, `a27`, new `a28-protocol-resilience.sh`, and perf bounds in `test_kori.nim`, `AR-05`).

## [0.11.0] - 2026-12-02

### Changed

- The HTTP transport is qummy 0.9.2 instead of `std/asynchttpserver`. Routes, statuses, headers,
  JSON envelopes, request log, `/metrics`, admin gate and SSE framing are unchanged.
  - A body over 16 MiB gets a `413` on the declared `Content-Length` before a byte is buffered.
  - New limits where asynchttpserver had none: 64 KiB of headers, 30 s for the header phase,
    60 s for the body, 60 s keep-alive idle, 300 s to write, 4096 connections.
  - 64 transport workers cap in-flight requests, with a 256-entry queue and a `503` past it. The
    workers park and one dispatcher thread runs the `{.async.}` code, so each `Gateway` field
    still has one writer.
  - Stop keeps the two log lines and the exit codes: `0` when everything drained, `75` at the
    5 s ceiling with work left.

## [0.10.10] - 2026-12-02

### Fixed

- A chat body is no longer copied once per `{.async.}` frame on its way to the leg. `Request` is a
  value type holding `body: string`, and an async proc keeps its parameters in the closure behind
  the future it returns, so every hop of the chat path kept its own whole copy of the body
  (measured: +8.65 MB per hop for an 8.58 MB body, five hops deep). `dispatch` and `routeRequest`
  now take the request as `sink`, the two proxy doors move the body into one `Caller` ref, and
  everything below them carries that ref. A leg that needs no edit is handed the caller's own
  request: the body is duplicated only when a byte actually changes (the usage injection, a model
  rewrite, a clamped effort).
- The three top-level reads the walk needs before dialling (`model`, `reasoning_effort`, `stream`)
  are answered by one parse instead of three. Each `parseJson` built a full tree of the body to read
  one scalar (71 ms against 22 ms on an 8.58 MB body, measured), and the second and third trees were
  alive at the same time as the first.
- Together, on the same 7.34 MB body: 126 MB peak RSS (17.6x) before, 72 MB (10.1x) after on a
  local build; at 8.58 MB, 134 MB (16.1x) before and 92 MB (11.0x) after. The remaining floor is
  the transport's own `recv` plus `request.body`, which is `asynchttpserver`'s and not ours
  (measured 7.0x on the same body with no handler work at all).
- A coding agent session is no longer refused for outgrowing the body cap. `MaxRequestBytes` moves
  from 8 MiB to 16 MiB. An agent rewrites its whole history every turn, so a chat body grows
  monotonically and passes 8 MiB long before the context limit does: opencode was answered a bare
  `413` at 8,581,130 bytes (8.18 MiB) with no route and no row in `requests.jsonl`, because the
  transport refuses on the declared `Content-Length` before any handler runs (measured 2026-12-01,
  the two matching records in the host's Caddy access log). The same session direct to the provider
  worked, which is what made it look like a provider fault.
- `MemoryMax` on the unit moves from 512M to 1G, which is what makes the larger cap safe rather than
  a slower failure. Reading and forwarding a body cost about 15x its size in RSS on the production
  binary, and those pages are not returned to the OS afterwards (measured on qouver1 with the deployed
  binary: 1 MiB -> 15 MB, 4 MiB -> 61 MB, 7 MiB -> 106 MB, linear; the deployed container was already
  at 458 MB of its 512M ceiling on ordinary traffic). The copy fix above brings that to about 10x,
  and a 16 MiB body stays around 160 MB; the 1G ceiling keeps room for the sessions that arrive at
  once instead of turning the first large request into an OOM kill.

### Changed

- `a17` measures the new boundary instead of the old one. A17a now asserts an 18 MiB body is a `413`
  on the declared length with RSS flat, and the new A17e sends the exact 8,581,130-byte body the old
  cap refused and requires the leg to answer `200`, so the regression is the case and not a comment.
  `README` and the constant's comment say 16 MiB and why, and the unit's leak-guard comment now
  derives its ceiling from the cap instead of calling 512M a measurement.

## [0.10.9] - 2026-11-27

### Fixed

- `ops/scripts/deploy-vps.sh` derives the deploy lock's timeout from the image wait instead of
  keeping a separate 1800 s constant. A queued run waits for the one ahead of it, and that run can
  now spend up to 20 minutes polling the registry (`IMAGE_WAIT_ATTEMPTS` x 20 s), so the lock
  expired before the run it was waiting for finished and the push was dropped. The default is now
  two windows plus ten minutes (`IMAGE_WAIT_SECONDS * 2 + 600`, 3000 s), still overridable with
  `KORI_LOCK_WAIT_SECONDS`. The wait interval is one constant (`IMAGE_WAIT_INTERVAL`) rather than
  a literal in the loop, and the dry-run computes the floor from the script's own defaults instead
  of a copy of the numbers.
- The env file is now sourced before those tunables are expanded, so `KORI_IMAGE_WAIT_ATTEMPTS`
  set in `kori-prod.env` reaches both the wait loop and the lock; the derivation must not read
  them from above the sourcing. `tests/dryrun-deploy.sh` scenario 16d runs a 1-attempt window from
  the file and asserts the give-up line and the lock both used it.
- `ops/scripts/rollback.sh` takes the same deploy lock with the same derivation (1800 s predated
  the 20-minute window), so a manual rollback queued behind a deploy waits as long as that deploy
  can run instead of timing out on a run that is still healthy. It reads the same three knobs from
  `kori-prod.env`, by parsing the names rather than sourcing the file: a window raised in that file
  reaches both scripts, and a recovery run still starts when the file holds a line that is not
  shell. A value that is not a number warns and falls back to the default.
- The dry run's lock floor is computed from the tunables as the script writes them, including
  `${KORI_...:-60}` and an `export` prefix, and an unreadable tunable now fails instead of sinking
  to zero. A parse that found nothing collapsed the floor to 600 s, so a hardcoded 640 s lock
  passed with a 120-attempt window; `tests/dryrun-rollback.sh` reads its floor the same way.
- `ops/scripts/rollback.sh` reads a knob the way the deploy's sourcing does: a trailing comment
  (`KORI_IMAGE_WAIT_ATTEMPTS=120 # widened`) and trailing whitespace are stripped before the value
  is validated. Keeping them made the rollback fall back to 3000 s while the deploy held 5400 s
  for the same file, which is the same one-timeout-becomes-two this release set out to remove.
  A name the file defines, even with an empty value, now shadows the caller's environment the way
  sourcing does. `tests/dryrun-rollback.sh` runs all three forms against the resulting lock wait.
- `tests/dryrun-deploy.sh` scenario 16 asserts the image wait loop sleeps `IMAGE_WAIT_INTERVAL`
  verbatim. The floor is derived from the tunable declaration, so doubling the delay inside the
  loop widened the real window while the floor, the lock and the suite all stayed put.

## [0.10.8] - 2026-11-27

### Changed

- `ops/scripts/deploy-vps.sh` waits 20 minutes for the image instead of 15
  (`KORI_IMAGE_WAIT_ATTEMPTS`, default 45 -> 60 attempts of 20 s). The 0.10.7 webhook gave up 26
  seconds before the image existed: merge 14:44:50Z, image published 15:00:41Z, 15 min 51 s end to
  end. Only that default changed; the fail-closed "nothing to deploy" exit and the cosign verify
  in front of the container swap are byte-identical to 0.10.7.

### Fixed

- `ops/caddy/Caddyfile.kori.example` describes the live edge instead of the one it hoped for.
  Since 2026-11-26 the zone runs a single `http_ratelimit` rule, 20 requests per 10 s keyed on
  `ip.src` + `cf.colo.id` with a 10 s block, and `ai.qouver.com` shares that one bucket with
  `api.qouver.com` because the plan allows a single such rule. The ceiling is 120 req/min per IP
  per colo, not 60. Comment only: no config line and no `rate_limit` block changed.

## [0.10.7] - 2026-11-26

### Fixed

- `redactUrl` now redacts after the scheme prefix whenever the value carries an `@` anywhere, so the
  three shapes that printed a credential as the authority at 0.10.6
  (`http://user:8443/rest@SECRET7/v1`, `https://host/user:pw@h2/v1`, `https://////user:pw@h.test`)
  read `scheme://<redacted>` (F1c). One rule instead of the six shape heuristics that were each wrong
  in a new shape, because a credential is itself shaped like a host. Cost, declared and intentional:
  a clean URL with a literal `@` in its path or query (`https://h.test/v1/a@b`) redacts too. Dialing
  is unaffected; `parseUri` still reads exactly the configured value. Pinned in
  `tests/unit/test_kori.nim`.

- The dash site answers `404` on `/healthz` for every query and trailing slash, so the anonymous body
  no longer prints the running version and revision after a deploy re-renders the edge
  (`ops/caddy/Caddyfile.kori.example`). The ai site keeps its `401` without a bearer.

### Changed

- The `image-api` job exports its GitHub Actions cache with `mode=min` instead of `mode=max`: the
  2026-11-26 export was cancelled after ten minutes and skipped cosign, which left the image
  unsigned for 42 minutes.

- The `image-api` job pushes the image by digest with no tags, signs that digest, then creates
  `:sha-<sha7>` and `:main` from the signed digest and verifies both (F2-5). A tag can no longer
  exist before the signature does, so the 42-minute unsigned window of 2026-11-26 cannot repeat.
  `mode=min` and this change ship together; the tags are created after `cosign sign`, not before.

- The Config page's System One block says what the flag actually does: the note now reads
  `weight used when systemone_balance is on` instead of implying the legs are unused while the flag
  is off, and a leg marked `disabled` renders in the dead colour instead of the same grey as an
  enabled one.

- `ops/systemd/kori-api.container` states in `[Unit]` why it declares no
  `After=qouver-postgres.service`: kori has no database, and on the 2026-11-26 18:17 boot it listened
  on `:8787` four seconds before Postgres was ready, with no DB line in its journal.

## [0.10.6] - 2026-11-26

### Added

- `systemone_balance: true` (new, default `false`) gives the System One door the chat door's weighted
  pick: the first `systemone.legs` pick is smooth weighted round-robin over the eligible legs, and the
  rest of the walk stays config order for failover (DEC-28). `systemone.legs[].weight` (1-1000,
  default 1) is the share, published in `/admin/config` beside the flag. `systemone_balance: false`
  leaves the System One walk exactly as DEC-19 wrote it and the weight inert, even when the chat
  door's `balance` is on.

- `./task phase2 <requests.jsonl>`: the phase 2 measurement. Per prompt-size bucket (`<=32`, `33-128`,
  `129-512`, `>512` KiB) it prints n and the p50/p90/p99 of `prompt_kib` and `header_ms`, nearest
  rank, plus how many lines it skipped for lacking the two fields and the share of requests whose
  first leg hit its header deadline (`failover_reason: header_timeout`). No production log carries
  them until 0.10.5 is deployed, so it reads a file and stays out of `check`;
  `tests/dryrun-phase2.sh` proves the arithmetic on a fixed sample.

### Changed

- The Config page's provider and model-alias checkboxes now carry accessible names that say what
  they control (`opencode-go provider`, `deep model alias`), with the role and state moved into
  `aria-describedby`. No layout or behaviour change: the 360 px and 1280 px passes and the keyboard
  focus order stay as they were.

### Fixed

- The Overview's latency table printed every percentile under a second as `0.0s`, because it shared
  the page's `secs()` formatter. The table exists to compare prompt-size buckets, and on a 60-row
  local sample every one of the five buckets showed `0.0s` while the same file queried directly gave
  p50 62, 61, 62, 66 and 62 ms. A value below a second now prints in milliseconds; a second and above
  is unchanged. The cell's `aria-label` already carried the exact milliseconds, so the accessible
  value was correct and only the visible text was not.

- `redactUrl` no longer tries to keep the host of a `base_url` that carries a credential. When the
  authority holds an `@`, or ends in a colon whose tail is not an all-digit port while an `@` sits
  past the next separator, `/admin/config` prints `scheme://<redacted>` and nothing else from that
  URL. The credential was already hidden; the host used to be kept beside it, and keeping it is what
  printed a token as the authority six times in a row (F1c, F1f, F1g, F1h, F1i, F1j): every rule that
  judged the survivor by shape accepted a dotted credential (a JWT, an `sk.live.…` key) as a host,
  because a credential is shaped like a host. The rule now reads only the authority and never what
  survives it, so there is no survivor to judge.
  Cost, declared: a URL that carries a credential no longer shows which host it points at, and a
  query or a fragment beside such an authority is not printed either. A `base_url` with no `@` is
  untouched, including its host, port and path (`https://api.commandcode.ai/provider/v1`,
  `http://127.0.0.1:8090/v1`), and a query that names a key is still dropped. An `@` in the path or
  query of an otherwise clean authority stays, because no credential can put it there.
  Still open, tracked as F1c: the rule fires on an `@` inside the authority, and three shapes keep
  their `@` outside it or have no authority at all. They print unchanged:
  `http://user:8443/rest@SECRET7/v1` (a password whose digit run fills the port slot),
  `https://host/user:pw@h2/v1` (userinfo after a path) and `https://////user:pw@h.test` (an empty
  authority). Each is indistinguishable from a real port, a real path and a real empty authority.
  `parseUri` reads `user` or `host` as the host in the first two, so `dial()` connects there instead
  of the host written in the string: the credential does not reach the leg it names, but it is not
  hidden either. The empty-authority shape parses to no host at all, so nothing is dialled from it.
  All three print at 0.10.4 as well. Needs its own ticket.

- A write token now works as a bearer on the read GETs (`/admin/state`, `/admin/config`,
  `/admin/log`) (DEC-27, amended). It could already read through a write session; the bearer form
  answered `401`. The read token stays read-only, and a bearer of neither token is still `401`.

## [0.10.5] - 2026-11-25

### Added

- `prompt_kib` and `header_ms` on the request log line (DEC-26), both optional and last, so an older
  line still parses and a reader that knows only the nine keys sees the same row. `prompt_kib` is the
  prompt body in KiB; `header_ms` is body-sent to first response byte, recorded only on the leg that
  answered. `A23` and the two new log keys are proved end to end.

- The four header-deadline numbers are config, not compiled constants: `timeouts.header_ms_stream_base`,
  `header_ms_stream_slope_per_kib`, `header_ms_stream_max` and `header_ms_non_stream`, with the
  current numbers as defaults, validated at load and published under `timeouts` in `/admin/config`
  (DEC-26). A config that names nothing behaves exactly as before.

- `PUT /admin/overrides` (DEC-27): the dashboard's only write. Two switch maps and one confirm flag,
  patched into `config.json` by text so no credential byte is re-serialised, validated by the boot
  loader, written `.bak`-first at 0600, and applied in memory at once with a reload requested. Its own
  token file (`KORI_ADMIN_WRITE_TOKEN_FILE`); a missing file answers 404, the read token answers 403,
  a write session lives 12 h and must carry `X-Kori-Write: 1`; switching the last serving provider off
  is 409 without `confirm_last_leg`; a size or mtime change between read and write is 409.
  `/admin/config` reports `enabled`, `serving` and `override` per leg, `overrides`, and
  `admin_writes`.

- The Overview's latency-by-prompt-size table (p50/p90/p99 over `<32`, `32-64`, `64-128`, `128-256`,
  `>=256` KiB, nearest rank, sample size in the caption) and a prompt-size filter on Requests. The
  config page gains one switch per leg and one per model alias, a `no provider is serving` banner, the
  router's own `skipped`/`cooling`/`serving` word from `/admin/state`, and a modal confirm for the
  last leg.

### Changed

- When no leg can serve, the answer is `503 all_legs_cooling` with `Retry-After` equal to the body's
  `retry_after_s` instead of a `502` labelled with a leg that was never dialled; zero enabled legs
  answers `503 no_leg_enabled` (DEC-26). A request that dialled and failed keeps its `502`.
- A gateway with one enabled leg caps a header-timeout rung at 15 s instead of 60 s.
- A quota `429` that names `Retry-After` is believed, clamped to 60–900 s. A `429` that is not a quota
  is `rate_limited_429` on a 5–120 s clock, fails over, and the last leg's own body and `Retry-After`
  reach the caller.
- Verified against the real client before shipping: opencode v2.4.1 retries a `503` exactly as it
  retries a `502` and honours `Retry-After`, so the all-cooling answer stays `503`. jev is not
  installed on the build host, so its retry policy stays unverified.
- The committed `ops/etc/config.json.example` chains `opencode-go-jev` ahead of `commandcode-jev` on
  the System One door, and takes a fourth value, `KORI_OPENCODE_GO_API_KEY`, in
  `ops/scripts/kori-config.sh` (DEC-25). No binary behaviour changed: the door already sends each
  leg its own `model` id. Verified on qouver1 2026-11-25 — `POST /v1/systemone` answered from
  `https://opencode.ai/inference/go/systemone/v1` in 418 ms and the log line carries
  `route: opencode-go-jev`, `tokens_in: 299`, `tokens_out: 32`.

## [0.10.4] - 2026-11-24

### Changed

- `header_timeout` is the one failure class with a ladder instead of a flat cooldown. The first
  timeout cools the leg for the header window it just waited, clamped to 5–60 s: 15 s on the
  streaming door, the 60 s cap on the 90 s non-stream and System One doors. Each further timeout in a
  row without a served request doubles the rung inside the same clamp, and a served request resets it.
  Measured on qouver1, 16–24 Nov: 90 of the 99 instant `502`s fell inside 90 s of a header timeout,
  because one blink on the only enabled leg meant a minute with nothing to dial. `/admin/config`
  publishes `cooldowns.header_timeout_s` and `cooldowns.header_timeout_max_s`. `a22` proves it end to
  end against a real binary, all three door shapes: a 15 s rung on the streaming door, the leg
  dialled again and serving once it is over, and the 60 s cap kept on the 90 s non-stream door so a
  probe can never cost more than the cooldown it waited out. `DEC-23`.

- `TCP_NODELAY` is set on every upstream dial and on every accepted client socket (`DEC-24`). A
  request head is a few small writes, so Nagle held the tail until an ACK before the provider was
  given anything to work on; the 1 s JEV door pays 4.9% of its wall time in a fresh handshake, and a
  stall inside that is a larger share there than on a 7 s completion.

## [0.10.3] - 2026-11-24

### Fixed

- `./task release --push` refuses to publish unless `HEAD` is `main`. A release tag is permanent
  under `protect-release-tags`, and a feature branch is a new ref, so before this guard the push
  succeeded and the undeletable tag left with it. The guard sits in `task`, not in the vendored
  `task.d/release.sh`, and is exercised by `tests/dryrun-release.sh` against a real bare origin.

- `./task release --no-push` no longer leaves the shared script's closing advice to publish a
  branch tag. Off `main` it printed "Publish with: `git push origin HEAD vX.Y.Z`"
  (`task.d/release.sh:165`), and following that verbatim published a permanent tag on a commit that
  never reaches `main`: a branch push is a new ref, so `protect-release-tags` never sees it. The
  line lives in the file vendored byte-identically into seven repos, so `task` drops it and says to
  tag `main` by hand after the merge instead. `--no-push` off `main` still runs, and the local tag it
  leaves is still allowed.

## [0.10.2] - 2026-11-24

### Fixed

- `ops/scripts/kori-config.sh` keeps both backups when two `--force` runs land in the same second.
  The copy was named down to the second only, so the second run overwrote the first backup:
  retention still reported two files while one existed, and the credentials it replaced were gone.
  The name now carries the pid. `tests/dryrun-config.sh` pins the clock so the old code fails the
  assertion on a fast runner as well as a slow one; CI caught the original on main at `21b6018`,
  where the same commit had been green on its pull request minutes earlier.

## [0.10.1] - 2026-11-24

### Fixed

- `ops/scripts/smoke.sh` matches the nested 405 envelope that 0.10.0 introduced. It still grepped
  0.9.1's flat `"error":"method not allowed"`, so the deploy of 0.10.0 on qouver1 was rejected by
  the release gate at `smoke.sh:152` and rolled back to 0.9.1 at 2026-11-24 10:52 WIB, on a host
  whose binary was answering the new, correct body. `tests/dryrun-smoke.sh` now stubs the same
  nested body, and `acceptance/a13-parity.sh` asserts the exact body against a real binary, so the
  next change to the envelope turns CI red instead of the deploy gate.

## [0.10.0] - 2026-11-24

### Changed

- The streaming first-byte deadline is now a rule instead of a constant: 15 s, plus 100 ms per
  KiB of request body, capped at 60 s. A 50k-token prompt is about 200 KiB and gets roughly 35 s;
  a short prompt keeps the old 15 s exactly. This follows the measurement of 2026-11-22, where p90
  first byte on `commandcode` was 20.8 s for those prompts, so a flat 15 s failed a healthy leg
  nine times a day and walked legitimate traffic to the fallback leg. `/admin/config` publishes
  the floor, slope and cap as `header_ms_stream`, `header_ms_stream_slope_per_kib` and
  `header_ms_stream_max`. `acceptance/a3-deadlines.sh` proves both ends: a small body still times
  out at 15 s, and a 200 KiB body is served after 17 s by the same slow leg, with no failover.

### Removed

- `aliasModel`, an exported helper with no production caller. `handleChat` resolves per-leg aliases
  inline; `a12-model-map.sh` covers the behaviour end to end, so the unit test that exercised the
  helper alone was removed with it.

### Fixed

- The five inlined `405` answers (`/healthz`, `/v1/models`, `/metrics`, `/v1/chat/completions`,
  `/v1/systemone`) go through `respondMethodNotAllowed`, so each one carries an `Allow` header and
  a HEAD gets no body. Before, five copies dropped the header, which RFC 9110 requires on a 405.

## [0.9.2] - 2026-11-23

### Fixed

- A provider that answers **402** now enters the dead-route class instead of falling through to
  the passthrough branch. Before, `failureToken` had no 402 branch, so a leg out of credit stayed
  "healthy" in rotation, no `failover_reason` was written, and the provider's own billing body
  was handed to the caller unchanged. This is the sinarcloud incident of 2026-11-22 seen from the
  code side. The new token is `billing_402`; it takes the same 900 s capacity cooldown as
  `quota_429`, rotates through an API-key pool like a dead credential, and moves the capacity
  counter rather than the availability one. Covered by `acceptance/a21-billing-402.sh` and two
  unit assertions, so the branch cannot be dropped silently again.

### Changed

- `acceptance/run-all.sh` refuses a `KORI_BIN` whose embedded version is not `VERSION`. The
  default binary path is gitignored, so a stale build used to report a green suite for code it
  was not built from; on 2026-11-23 two readers of this tree described two different binaries
  and both concluded wrongly from it. The guard is skipped when `strings` is unavailable.

## [0.9.1] - 2026-11-21

### Fixed

- `acceptance/a18-log-write.sh` now proves the serving leg by counting the stub's dials instead of
  reading `.route` off the request log that the case itself breaks with `ulimit -f`. BSD let one
  append through the cap and Linux refused it, so the same tree passed on macOS and failed on the
  Ubuntu runner; v0.9.0's tag pointed at a commit whose CI was red for that reason. Test-only
  change: the gateway binary is byte-identical to 0.9.0.

## [0.9.0] - 2026-11-21

### Added

- A readiness probe for the gateway: `kori-readyz.service` and `kori-readyz.timer` ask
  `/healthz` every five minutes and page through the host's `alert@` unit when the answer is
  not `200`. `Restart=always` reacts to a process that exits, and nothing reacted to one that
  stays up and stops answering; `OnFailure=` on `kori-api` itself had never fired on qouver1.
  `/healthz` is the probe target on purpose: it stays open (`DEC-20`), so the probe needs no
  credential and cannot fail because a token file went missing. `deploy-vps.sh` installs both
  units into `~/.config/systemd/user`, not the quadlet directory, where systemd answers
  `LoadState=not-found` for a timer. A deliberate stop (a deploy or a rollback) trips the probe
  too; that is the intended signal, and `README.md` says how to read it.
- `/metrics` counts request-log lines that never reached the file:
  `kori_log_write_failures_total`, a counter with no labels. The gateway keeps serving when the log
  cannot be written, so a full disk that stopped the log looked exactly like a healthy gateway —
  nothing in `/metrics` moved, and the only way to learn was to read the log and notice lines
  missing. The tally sits in one `recordRequestLog` proc that both request paths reach the file
  through, not in `appendLine`, which takes only the `RequestLog`: tallying there would have meant
  passing the gateway into the log or reaching for a module global, and the two copies of those
  four lines had already drifted apart once. Acceptance case `a18-log-write` induces the shape with
  a file-size limit rather than a full disk, and proves the request is still served, the counter
  moves once per lost line, the file gains no line while `/admin/log` keeps reporting the file's
  own count, and an outage is one stderr line.

### Fixed

- `deploy-vps.sh` treated a missing `scripts/smoke.sh` as a passed release gate
  (`return 0`, "gate skipped"). It is an `ERROR` now, so the deploy takes the existing
  rollback-to-`:prev` path and never writes `.deployed_rev` without a smoke behind it. The same
  pass gives `logs/smoke.log` the 0600 mode `logs/deploy.log` already had, and logs an empty
  `KORI_EDGE_TOKEN` instead of skipping the edge render in silence.
- `rollback.sh` is now the same production surface as the deploy: it takes the deploy lock on fd 9
  (it used to retag `:local` and restart the unit while a deploy was pulling), narrows `deploy.log`
  to 0600 instead of creating it with the caller's umask, and writes the image's own revision label
  to `.deployed_rev` instead of `rollback-from-<sha>` — a phrase every later deploy read as
  `PREV_MAIN` and silently fell back to `REV^`.
- `preflight.sh` checks `cosign`, which `deploy-vps.sh` hard-requires before it tags `:local`.
- `ops/scripts/kori-config.sh --force` renamed the new provider config over the live one and kept
  nothing, on the one file that holds every credential and whose usual reason for being rewritten
  is that the new values do not work. The old file is now copied 0600 beside it (`.bak-<stamp>`)
  before the rename, and the newest two are kept.
- The dashboard could stop refreshing for the rest of the page's life and say nothing. `getJson`
  called `fetch` with no timeout and no `AbortSignal`, and `runRefresh` guarded the 5 s tick with a
  module-level `busy` flag cleared only in its `finally`: one read that never settled left `busy`
  true, so the tick returned immediately, the page froze at its last render, and "refreshed Ns ago"
  kept counting up as if it were live. Every read now aborts at 4 s (`READ_TIMEOUT_MS`, under the
  tick on purpose, so one stuck read costs one tick and never starves the next) and reports the
  timeout as ordinary failed-call data, which keeps the existing contract: a failed refresh keeps
  the last good render, and a `401` still goes to the login page. `runRefresh` carries an 8 s
  watchdog as a second net, for a promise that hangs above `fetch`, and an `attempt` counter keeps
  a stale promise that settles late from painting "refreshed" over a newer failure. `signIn` and
  `signOut` carry the same signal, so a hung login re-enables the button and says the gateway did
  not answer instead of sitting on "checking" for ever.
- A rotation whose reopen failed left the closed fd number in `log.fd`, and the kernel hands that
  number to the next open anywhere in the process, so the request log could append its lines into
  an unrelated file. The field is `-1` now, and each append retries the open once by path: a full
  disk or a dropped mount is the condition that clears, and an append that never retried would
  stay broken after the cause was gone. An outage writes one stderr line instead of one per
  request, recovery writes one more, and the byte counter follows the file that is actually open,
  so the next rotation fires at the right size.

### Changed

- `./task gate-full` now covers the two CI gates that had no local equivalent. `./task secrets` runs
  gitleaks over the whole history instead of the `merge-base origin/main..HEAD` range `./task gate`
  scans, so a leak older than `origin/main` is visible on a laptop and not only in CI's `security`
  job; `./task audit` runs `pnpm audit --audit-level=high` in `apps/web`, the dependency CVE gate
  that lived only in CI's `image-web` job. Both are separate targets as well, because `gate` may not
  need a registry or a whole-history walk, and `gate-full` is where a release can afford them.
- `deploy-vps.sh` no longer restarts Caddy for a byte-identical edge block. The render always
  rewrote `caddy/site.caddy`, so every deploy ran `systemctl restart caddy`, and Caddy's own unit
  sets `TimeoutStopSec=5s`: the restart was a `SIGKILL` that cut every completion and every SSE
  stream in flight (four `Failed with result 'timeout'` lines in qouver1's journal by 2026-11-21).
  The rendered bytes are now compared against the file that is serving, and an identical block
  skips both the rename and the restart. The comparison is on the rendered output and not on the
  template, so a rotated `KORI_EDGE_TOKEN` still restarts. Validate and rollback are unchanged.
- `./task gate-full` runs `acceptance/run-all.sh`, the same end-to-end suite CI's `nim` job runs. It
  ran `acceptance/selftest.sh`, which proves the harness's own assertions fire both ways and never
  touches the router, so the laptop gate was green on a tree CI would fail. A green local gate now
  means what CI means, at the cost of the suite's runtime.
- CI runs the same shellcheck file list as `./task ops` (`task` and `tools/gen-version.sh` were
  never linted there), the new `tests/dryrun-rollback.sh`, and `tests/dryrun-config.sh` with the
  built binary, so the config-fill and real-parser block finally run in CI.
- `retention.yml` drops the `OWNER` env the prune script never reads.

### Security

- The anonymous transport is bounded before anything is buffered. `MaxRequestBytes` is 8 MiB, down
  from 32 MiB, and the declared `Content-Length` is now checked on the framing pass, so an oversized
  body is a `413` with memory flat instead of an allocation: one 30 MiB `POST /session/login` used to
  move RSS from 6 MB to 190 MB inside a 512M container and then answer `401`. `readTimeout` is 30 s,
  so a half-sent header block is released with a `408` instead of holding its socket and buffers for
  the life of the process.
- The login window throttles a failed attempt, not the credential (`DEC-21`, narrowing two
  sentences of `DEC-20`). `/session/login` is reachable unauthenticated, so the global counter let
  five wrong tokens lock the owner out of their own dashboard for the rest of every window, for
  about one request a minute. The token is compared first; only a mismatch is counted and `429`'d,
  so the throttle survives and the lockout an anonymous caller could trigger is gone.
- `ai.qouver.com` and `dash.qouver.com` import the host's shared `(security)` snippet, so both legs
  answer `Strict-Transport-Security`, `X-Frame-Options` and `Referrer-Policy`. They were the only
  site blocks on the host that did not, and Cloudflare forwards what the origin sends, so the header
  could come from nowhere else. `smoke.sh` asserts the HSTS header with the real bearer instead of
  status codes alone, and a dryrun scenario requires it to go red against a header-less origin.
- `respondJson` and `respondMethodNotAllowed` set `no-store` and `nosniff` in one place instead of
  the four routes that each forgot them, and `/metrics`, which builds its headers by hand, sets
  `nosniff` itself. `HEAD` now declares the length a `GET` answers and sends no body.

## [0.8.2] - 2026-11-20

### Changed

- CI/CD v2.0: one local gate (`./task gate`, `./task gate-full`), one release mechanism
  (`./task release`, no push without `--push`), the golden contract job renamed to `preflight`
  and required by every expensive job.

## [0.8.1] - 2026-11-19

### Changed

- The admin session lifetime is 30 days (`Max-Age=2592000`, up from 12 hours), at the owner's request:
  one paste of the token covers a working month. Everything else about the gate is unchanged. A stolen
  cookie now stays useful for that month, so a suspected leak means a new token file plus a restart of
  `kori-api`.

## [0.8.0] - 2026-11-19

### Security

- The admin surface is gated (`DEC-20`). `/admin/*`, `/metrics`, `/healthz?deep` and the five
  dashboard pages now need one shared token, sent as `Authorization: Bearer` by a script or a scrape,
  or carried as the `kori_admin` cookie a browser gets from `POST /session/login`.
  `POST /session/logout` drops the session; both live outside `/admin/`, which stays GET/HEAD-only with
  `405` on every other method. Five failed logins in five minutes answer `429`, counted globally.
  The token is a file, `KORI_ADMIN_TOKEN_FILE`, default `/etc/kori/admin.token`, read on every
  request, so a new value takes effect for new logins without a restart; a session already issued is
  checked against the session table, so rotating a token that may have leaked is the new file plus a
  restart of `kori-api`. It never sits in `config.json`,
  in `/admin/config` or in the request log. A host with no token file, or an empty one, answers `404` on
  every gated surface rather than `401`: the dashboard stays dark until the file exists, and a
  gateway with no admin token does not advertise that it has one. `/healthz` and `/v1/*` are
  unchanged, and `/healthz` is now the deploy gate: `deploy-vps.sh`, `rollback.sh` and `smoke.sh`
  probe it instead of `/admin/state`. One shared token means no per-person identity and no MFA.

### Fixed

- `ops/etc/config.json.example` priced the wrong ids. It carried `deepseek-v4.1-flash` at
  0.27/1.10 and `glm-5.3-flash` at 0.60/2.20, which are the caller names of the 0.6.x
  opencode-go leg, while a leg's price is looked up by the id that leg actually sends
  (`DEC-16`). A config regenerated from the template therefore logged no `cost_usd` on the
  commandcode and sinarcloud legs and none at all for a System One decision. The template now
  prices the ids the two chained legs send: `deepseek/deepseek-v4.1-flash` and
  `deepseek/deepseek-v4-1-flash` at 0.30/1.20, `z-ai/glm-5.3-flash` at 0.15/0.50 and
  `typesafe/jev-1.14.0` at 0.042/0.0 — the prices the host ran on 2026-11-18 — and keeps the two
  caller-name entries above, for a config that still chains the old leg.

### Changed

- The dashboard footer names the gate it actually sits behind ("read-only · token required") instead
  of claiming the surface is loopback only, which stopped being true when `dash.qouver.com` was
  published. A browser without a session is sent to `/login.html`; a script gets `401` JSON.
- `ops/etc/config.json.example` now chains the two legs qouver1 actually runs: `commandcode` as
  primary and `sinarcloud` as fallback, each with the `model` id it is sent (`deepseek/deepseek-v4.1-flash`
  and `deepseek/deepseek-v4-1-flash`). The `opencode-go` leg is gone from the template, because a config
  regenerated from it produced a three-leg chain the host does not run and needed three OpenCode OAuth
  values nothing would use. `ops/scripts/kori-config.sh` now requires a value only when the template
  carries its placeholder, so the two-leg template needs the two `api_key` values alone; adding the leg
  back to the template makes the OpenCode values required again.

## [0.7.0] - 2026-11-18

### Added

- `POST /v1/systemone`: a second door for a decision model that is not a chat model (`DEC-19`). The
  caller's body is forwarded byte for byte with one field replaced, the top-level `model`, so a
  caller name such as `jev-latest` becomes the provider id the leg is configured for. The answer is
  returned untouched. Its upstreams live in a separate `systemone.legs` block, tried in config
  order with the same dead-route classification, the same 60 s / 900 s cooldowns and the same
  one-line log and `/metrics` counters as the chat door. A provider that refuses the model
  (`unsupported_model`, "not supported on this endpoint") is a bad leg, so the walk moves on; a
  plain `400` is the caller's and reaches the caller unchanged. A config with no `systemone` block
  answers `404` on the route, so nothing changes for an existing config. `/admin/config` reports the
  block beside the chat legs, and `/admin/state` reports each System One leg's state and cooldown.
- `SIGHUP` reloads the config without a restart: legs, keys, models, aliases, efforts, `prices`,
  `balance` and the log rotation policy are applied in place after the new file parses and
  validates. A file that does not is refused whole, `/admin/config` records the error under
  `reload`, and the process keeps serving what it had. Cooldowns, latency history and live OAuth
  tokens follow a leg by name, so a reload is not a restart and a stream in flight is not cut
  (`DEC-15`).
- `prices` turns tokens into money: USD per million tokens per model id, with `"*"` as the
  catch-all. The request line gains `cost_usd` as a twelfth, conditional key when the answering
  leg's model is priced and the provider reported tokens; `/admin/state` sums it into
  `window.cost_usd` and `/metrics` prints `kori_cost_usd_total` (`DEC-16`).
- Log retention: `log.rotate_bytes` rotates the live file at that size, `log.keep` (default 2)
  says how many rotated files stay. Rotation is checked before the write, so a line is never
  split, and it is off unless configured (`DEC-17`).
- `GET /metrics`: Prometheus text exposition with per-route request counts, status classes,
  failover reasons, cooldowns started, a live cooling gauge, a latency histogram in milliseconds,
  the window's cost, the reload count and a `kori_info` build marker. No library and no second
  source of truth: the counters increment where the log line is written (`DEC-18`).

### Documentation

- The docs stop describing shipped work as absent. `docs/ARCHITECTURE.md` no longer lists
  credential refresh as unbuilt, its module table names every section the binary has, and its "Not
  built" list is the real one (non-chat endpoints, cost caps, cache, caller identity, HA, log
  compression). `README.md` moves to 0.6.2, mentions retry, the key pool and `/v1/models`, and its
  deploy paragraph no longer claims nothing runs on a host.

## [0.6.2] - 2026-11-18

### Added

- `GET /v1/models`: the model list derived from this config, for the clients that probe one
  before they will talk to a gateway. One entry per `kori/<alias>` (deduplicated across legs,
  because one caller name is one model) plus one per leg `model` id the config names. No
  provider is dialled and no credential is read, so it answers on a fresh process with every
  leg dead.
- `legs[].retries`: extra dials on the same leg before the walk moves on. Doubling pause from
  200 ms to a 2 s ceiling plus jitter; only `conn_refused`, `dial_timeout`, `header_timeout`
  and `upstream_5xx` are retried. Default `0`, so no existing config changes behaviour. A
  retry is not a failover, so the log line is unchanged.
- `legs[].api_keys`: an ordered key pool. A `401` or a quota `429` cools the key in use and
  the next live entry is tried on the same leg before the leg is blamed. `api_key` stays
  supported and is the pool of one. `/admin/config` reports `keys` and `keys_cooling`; no key
  value and no key index reaches any surface.
- `legs[].weight` above 1, with smooth weighted round-robin over the available primaries when
  `balance` is on. Equal weights are plain round-robin. `DEC-11` supersedes `DEC-8`, which
  refused every weight but 1.
- `/healthz?deep`: the same liveness plus per-leg state, cooldown, last success, last failure
  and window counters, read from router state with zero dials.
- Two named failure classes: `model_gone` for a `404` saying the model does not exist on a
  leg the alias table named (a caller's own id keeps its `404`), and `caller_fault` for a
  caller that hung up after the first byte, which no longer reads as `mid_stream_abort` and
  cools nothing.

### Fixed

- An effort skip followed by a credential `502` no longer reports zero availability movement.
  The suppression belongs to the `400` that names the caller's effort, so it is keyed on the
  answer the caller got instead of on the skip: Galih's LOW from the 0.6.1 gate.

## [0.6.1] - 2026-11-18

### Fixed

- A request the caller's own effort ended could be reported as a server failure. The `400`
  naming the unsupported value only fired when every leg in the walk was skipped for effort,
  so an alias mapped on some legs only, or a walk where another leg skipped as an unmapped
  alias, fell through to `502 all_legs_failed` carrying `alias_unmapped` while the log line
  said `effort_unsupported`. The stop is now decided from the dial count: no leg dialled and
  at least one leg skipped for its ceiling. A leg that was really dialled and failed keeps
  the `502`.
- That `400` no longer moves `window.failover_availability`. It dialled nothing, so it is not
  an availability failure; a skip the walk then served past still counts exactly as before.

### Changed

- README's thinking-effort section documents `"efforts": []` as a ceiling with nothing under
  it, which is not the same as the absent key, states that the ceiling is a cost and
  behaviour control rather than a security control, and records sinarcloud's measured
  provider ceiling: `none`, `low`, `medium`, `high`, `max` and the unranked `turbo` all
  answered `200` from the host, so `["low", "high"]` there is our own cost choice.

### Maintenance

- The `systemctl show` stub in `tests/dryrun-deploy.sh` answers an empty render when
  `FAKE_SYSTEMCTL_RENDER` is unset instead of defaulting to `loaded`, so an unset variable
  reads as a failed gate; each scenario sets `loaded` in its own baseline.
- `.gitignore`'s `config.nims` pattern is anchored to the repo root, so the tracked
  `apps/api/src/config.nims` is no longer covered by it.
- `apps/web/pnpm-workspace.yaml` parks GHSA-fc5q-39xc-vjpf (picomatch, high, no patched
  release, reachable only through vite's dev dependency chain) so `pnpm audit
  --audit-level=high` stops exiting `1` and the dist drift check in the Web job runs again.
  Parking a HIGH advisory is a security decision, so this one needs Galih's clearance before
  it reaches `main`.

## [0.6.0] - 2026-11-17

### Added

- Per-leg thinking-effort ceiling: `legs[].efforts` lists the `reasoning_effort` values a
  leg accepts, ranked `minimal < none < low < medium < high < xhigh < max`. A caller asking
  above the ceiling is clamped DOWN to the highest value the leg still accepts, never up;
  a leg whose list has nothing at or below the request is skipped without a cooldown, the
  same way an unmapped alias is, and when every leg skips the caller gets one `400` whose
  body type is `effort_unsupported` and which names the value. A leg with no `efforts` key
  has no ceiling, and a caller who named no effort is untouched.
- A conditional eleventh key in the request log, `effort_clamped`, holding `<asked>><sent>`
  for example `max>high`, written only when the answering leg pulled the value down. A
  request that never clamped keeps the nine keys it had. DEC-6 is amended accordingly.
- `glm-5.3-flash` as an alias on two legs: `opencode-go` maps it to `glm-5.3-flash` and
  `commandcode` to `z-ai/glm-5.3-flash`, so one caller name reaches each provider's own id.
  sinarcloud carries no glm alias on purpose, because it does not serve that model.

### Changed

- `ops/etc/config.json.example` now carries the effort ceilings for its three legs
  (`opencode-go` and `commandcode` `low, high, max`; `sinarcloud` `low, high`) and the two
  glm aliases. sinarcloud's ceiling is unmeasured and `medium` is left out of every leg
  until a probe says otherwise.

## [0.5.2] - 2026-11-17

### Fixed

- The `KORI_REVISION` build-arg guard tested only that the value was non-empty, so an argument
  of spaces passed it. `config.nims` then found nothing usable in the value, the build fell
  through to git, `.git` is not in the build context, and the image reported `dev` again with
  no error. That was the symptom 0.5.1 was meant to close. The guard now requires a git sha shape
  (lowercase hex, 7 to 40 characters) and fails the build otherwise.
- The revision reaches the startup line and `/healthz` verbatim, and nothing checked what it
  contained, so a newline or a control character in the build-arg could forge a log line. The
  same shape check in `config.nims` rejects it before the build, and the value is no longer
  trimmed into something the environment did not say.

## [0.5.1] - 2026-11-17

### Fixed

- An image built from this tree reported `dev` on `/healthz` and in the startup line. The
  revision was read from git inside the build context, and `.git` is not part of that context,
  so the answer depended on whether a checkout happened to sit next to the Dockerfile.
  `KORI_REVISION` is now a required build-arg that fails the build when it is missing, a new
  `.dockerignore` keeps `.git` out of the context, and `config.nims` prefers the environment
  over git, so a local build still reports the commit it was built from.

## [0.5.0] - 2026-11-17

### Added

- Per-leg `enabled`: a leg set to `false` keeps its place in the failover order but is never
  dialled, and `/admin/state` reads it as `skipped`.
- Per-leg `aliases`: a caller model of `kori/<alias>` resolves through each leg's own table,
  so one caller-facing name can reach a different provider id on each leg. A leg with no
  entry for the name is skipped for that request without a cooldown and records
  `alias_unmapped` in the log; a name no leg maps is a `400` with an `unknown_alias` body; the
  response `model` still names the provider id the serving leg actually sent.
- The request log carries a tenth key, `alias`, holding the caller's `kori/<alias>` exactly
  as sent and only on a request that named one. A request that named a provider id has no
  `alias` key at all, not an empty one. `/admin/log` takes an `alias` filter that matches only
  rows carrying the key.
- An alias is bounded at 256 bytes before any leg is touched: a longer name is a `400`
  `alias_too_long` whose body is fixed text that never repeats the name, and the log keeps the
  first 261 bytes of it (`MaxAliasBytes` plus the `kori/` prefix) so the line still says which
  request it was.

### Changed

- The deploy templates widen the stop budget so the drain fits inside it: the binary drains
  for 5 s, podman gets `StopTimeout=15` and systemd `TimeoutStopSec=25`. `StopTimeout` is
  written by the deploy because quadlet only honours it from podman 4.4; an older podman is
  detected and the key left out with a warning instead of being silently ignored. The unit is
  staged once, so the compare, the install and the gate read the same bytes, and an unchanged
  unit is no longer rewritten.
- `README.md` and `docs/DECISIONS.md` describe the ten-key log, the two leg fields and the
  request-side alias rules, so the feature can be switched on from the documents alone.

### Fixed

- A container stop no longer ends in exit 137. kori is PID 1 in its container, so the kernel
  discarded the `SIGTERM` podman sent, podman `SIGKILL`ed at its timeout, the unit failed and
  `OnFailure=alert@` fired a false critical on every deploy. The binary now installs
  `SIGTERM`/`SIGINT` handlers, closes the listener, waits up to 5 s for in-flight requests to
  reach zero and exits 0.
- The drain no longer reports an exit it did not have: it re-reads the in-flight count after
  the wait loop, and a cut-short drain prints `drained X of Y ... N still in flight` and exits
  75 instead of the line a clean drain prints. `75` is deliberately absent from
  `RestartPreventExitStatus`, so the service still comes back on its own.
- A request whose alias was unknown *and* whose legs were all cooling wrote a `400` body and
  then a `502` body on the same connection, with the status staying `400`. The cooling branch
  now sits behind the same flag the rest of the handler uses, so one connection gets one body.
- The alias log budget counts the `kori/` prefix (261 bytes), so a legal 252-256 byte alias
  survives whole and still matches its own `?alias=` filter, and the cut backs off to a rune
  boundary instead of leaving half a rune in the line.

## [0.4.0] - 2026-11-17

### Added

- OAuth credential refresh per leg: an expired token is refreshed before the dial, a `401`
  buys one refresh and one retry, the rotated credential is written back to the config, and
  a refresh that fails stops the request with `502` instead of failing over.
- A leg's `model` is the id that leg is sent (DEC-10): the caller's top-level `model` is
  replaced with it on that leg alone, so one gateway can chain providers that do not share
  model ids. A leg without `model` still forwards the caller's body byte for byte.
- `/admin/state` carries window token totals (`window.tokens_in`, `window.tokens_out`), summed
  from the usage each served request reported, and the dashboard shows them as a sixth
  readout so cost is visible without opening the log.

## [0.3.0] - 2026-11-16

### Added

- Gateway door `POST /v1/chat/completions`, one [OI]-compatible surface in front of an
  ordered list of provider legs.
- Ordered failover with cooldown: a dead leg is skipped without a dial until its cooldown
  expires, and the next leg is tried in config order.
- Dead-route classification for `401`, `400 MissingSessionID`, connection refused, dial and
  TLS timeouts, header timeouts, `5xx`, and quota `429` with its longer cooldown. Client
  errors that belong to the caller are returned unchanged and never fail over.
- Per-phase deadlines enforced by the binary: connect, TLS, response headers for streaming
  and non-streaming, idle between chunks, and a whole-request limit.
- Append-only request log, one JSON line per request with nine keys: `ts`, `route`,
  `status`, `latency_ms`, `tokens_in`, `tokens_out`, `failover_from`, `failover_reason`,
  `stream`. No header, body or credential is ever written.
- `stream_options.include_usage` is set on streaming requests that omit it, so token counts
  come from the provider instead of being estimated.
- Read-only admin GETs: `/admin/state`, `/admin/log` with paging and filters, and
  `/admin/config` with every credential redacted. Any other method under `/admin/` is a
  `405` that names `GET`.
- `/healthz`, reporting the version and the git revision the binary was built from.
- Read-only dashboard with four pages: Overview, Requests, Routes and Config, served from a
  static table compiled into the binary. No file is read from disk at runtime.
- Deterministic embed step `tools/gen-static.sh`, so a stale dashboard embed shows up as a
  git diff instead of shipping silently.
- Acceptance harness `acceptance/`, ten end-to-end cases against a real binary, plus a
  self-test that proves the harness fails when it should. Every case allocates a free port
  per run, so a run leaves nothing behind.
- `./task` as the single entry point for the checks: `ops`, `web`, `nim`, `check`, `help`.

### Security

- The config file holds every provider credential, is read from a path outside the
  repository, and is never baked into an image.
- The listener binds loopback by default; the container template publishes
  `127.0.0.1` only, and the edge template gates the door with a bearer token, a per-IP rate
  limit and a Cloudflare-range allow list.

### CI

- Seven jobs: `Contract`, `Security`, `Ops`, `Nim`, `Gate`, `Image: api`, `Web`. Every job
  has a 15-minute timeout, caches its toolchain, and passes event data through `env:`.
- The `Nim` job fails on static-embed drift and runs the acceptance suite against a release
  build.
- `Security` runs a gitleaks scan over the full history.
