# kori

An in-house LLM provider gateway: one Nim binary that exposes `POST /v1/chat/completions` over an
ordered list of provider legs with automatic failover, plus `POST /v1/systemone` for System One
decision passthrough. No Python, no Postgres, no migrations — one binary, one config file, and one
append-only JSONL request log.

## Status

Version is declared in [`VERSION`](VERSION) and released via annotated `vX.Y.Z` tags. Live
production revision is always authoritative at `GET /healthz` (`version` + `revision`) and in
`.deployed_rev` on the host.

## Routing & failover

A request walks the configured legs in order (`balance: false`), or picks the first primary by
smooth weighted round-robin (`balance: true`, `DEC-11`) before walking remaining primaries and
fallbacks. `POST /v1/systemone` keeps its own independent `systemone.legs` list and
`systemone_balance` switch (`DEC-19`, `DEC-28`). Once response headers arrive, a request is never
rerouted.

| Condition from a leg | Class | Cooldown |
|---|---|---|
| `401` | `auth_401` | 60 s (rotates pooled key first) |
| `400` with `MissingSessionID` | `missing_session_id` | 60 s |
| `404` model missing (mapped alias or System One) | `model_gone` | 60 s |
| connection refused | `conn_refused` | 60 s |
| dial / TLS timeout | `dial_timeout` | 60 s |
| header timeout | `header_timeout` | header window clamped to 5–60 s, doubling per repeat (capped at 15 s on single-leg gateways; `DEC-23`, `DEC-26`) |
| `5xx` or malformed upstream framing | `upstream_5xx` | 60 s |
| `429` plain rate limit | `rate_limited_429` | 5–120 s (default 30 s, honors `Retry-After`; last leg passes `429` through, `DEC-26`) |
| `429` quota body | `quota_429` | 900 s (honors `Retry-After` clamped 60–900 s) |
| `402` | `billing_402` | 900 s |
| other `4xx` | caller error (passthrough) | none |

Log-only reasons: `credential_refresh_failed` and `refresh_timeout` (stop immediately with `502`, no
failover, no stale bearer), `mid_stream_abort` (upstream died after first byte), `caller_fault`
(caller hung up after first byte; cools nothing), `alias_unmapped`, and `effort_unsupported`. When
no leg is eligible to dial, kori answers `503 all_legs_cooling` (with `Retry-After`) or
`503 no_leg_enabled` (`DEC-26`). When an opt-in `guard` limit trips, kori answers
`429 budget_exceeded` (`Retry-After: 60`).

### Aliases & thinking effort

- **Aliases (`kori/<alias>`)**: resolved per leg through `legs[].aliases`. Unmapped legs are skipped
  without cooldown; an alias no leg maps answers `400 unknown_alias`. Aliases over 256 bytes answer
  `400 alias_too_long` before touching any leg.
- **Thinking effort (`reasoning_effort`)**: top-level string ranked
  `minimal < none < low < medium < high < xhigh < max`. If a leg declares `efforts`, requests above
  its ceiling are clamped **down** to the highest accepted value (`"effort_clamped":"max>high"` in
  the log); requests below the leg's minimum (or against `"efforts": []`) skip that leg without
  cooldown, answering `400 effort_unsupported` if no leg can serve. Unranked values pass through
  untouched.

### Deadlines, retries, key pools & OAuth

Deadlines enforced by the binary itself:

| Phase | Default | Config key |
|---|---|---|
| connect / TLS handshake | 2 s / 3 s | — |
| response headers, streaming | 15 s + 100 ms/KiB, cap 60 s (`DEC-22`) | `timeouts.header_ms_stream_base`, `header_ms_stream_slope_per_kib`, `header_ms_stream_max` |
| response headers, non-stream / System One | 90 s | `timeouts.header_ms_non_stream` |
| idle between stream chunks | 120 s | — |
| whole non-streaming request | 300 s | — |
| whole streaming request / byte cap | 600 s / 64 MiB | `timeouts.total_stream_ms`, `timeouts.max_stream_bytes` |
| proxy concurrency cap | 56 of 64 workers (8 reserved for `/healthz` + `/admin/*`) | — |

- **Retries (`legs[].retries`, 0–5, default 0)**: retries `conn_refused`, `dial_timeout`,
  `header_timeout`, and `upstream_5xx` on the same leg with 200 ms doubling backoff (cap 2 s +
  jitter) before failing over (`DEC-12`).
- **Key pool (`legs[].api_keys`)**: ordered pool rotated on `401`, `402`, or quota `429` before
  cooling the leg (`DEC-13`). Cannot be combined with `oauth`.
- **OAuth refresh (`legs[].oauth`)**: single-flight refresh before `expires_at - refresh_skew_seconds`
  (5 s budget) or once on `401`, written back atomically (`0600`) into `config.json`.

### Request log & metrics

One append-only JSONL line per request — 9 core keys (`ts`, `route`, `status`, `latency_ms`,
`tokens_in`, `tokens_out`, `failover_from`, `failover_reason`, `stream`) plus up to 7 optional keys
when earned (`alias`, `effort_clamped`, `cost_usd`, `prompt_kib`, `header_ms`, `legs_cooling`,
`retry_after_s`). No header, body, cookie, or credential ever reaches the log. Opt-in size rotation
via `log.rotate_bytes` and `log.keep` (1–20, default 2; plain text, `DEC-17`).

`SIGHUP` reloads `config.json` in place without cutting active streams (`DEC-15`), carrying leg
runtime state by name and resetting `keyCooling` when a leg's `api_keys` change.

`GET /metrics` exposes Prometheus text (`0.0.4`): request/status/failover/cooldown counters,
`kori_route_cooling` gauge, latency histogram, `kori_cost_usd_total`, `kori_reloads_total`,
`kori_log_write_failures_total`, `kori_budget_exceeded_total`, `kori_info`, and `kori_transport_*`
metrics from `qummy`.

## HTTP surface & authentication

Raw request targets are validated before routing: anything not starting with a single `/` or
containing `%`, `//`, `/..`, `\`, or control characters is rejected with `400`. Responses carry
`X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer`, and
strict `Content-Security-Policy` on HTML pages.

| Path | Method | Auth | Purpose |
|---|---|---|---|
| `/v1/chat/completions` | POST | edge + optional `KORI_API_TOKEN_FILE` | OpenAI-compatible chat gateway |
| `/v1/systemone` | POST | edge + optional `KORI_API_TOKEN_FILE` | System One decision passthrough (`404` if unconfigured) |
| `/v1/models` | GET, HEAD | edge + optional `KORI_API_TOKEN_FILE` | Config-derived model & `kori/<alias>` list |
| `/healthz` | GET, HEAD | none | Liveness JSON (`status`, `version`, `revision`) |
| `/healthz?deep` | GET, HEAD | admin | Per-leg runtime state (zero upstream dials) |
| `/metrics` | GET, HEAD | admin | Prometheus exposition |
| `/admin/state`, `/admin/log`, `/admin/config` | GET, HEAD | admin | Router state + memory `recent[]`/`log_file`, bounded log tail, redacted config |
| `/admin/overrides` | PUT | admin write (`+ X-Kori-Write: 1` for cookie) | Toggle leg/model `enabled` switches (`DEC-27`) |
| `/`, `/index.html`, `/requests.html`, `/routes.html`, `/config.html` | GET, HEAD | admin | Embedded dashboard (`302 -> /login.html` for HTML, `401` JSON for scripts) |
| `/login.html`, `/assets/*`, `/fonts/*` | GET, HEAD | none | Login page and embedded static assets |
| `/session/login` | POST | none | `{"token":"…"}` -> `204` + `__Host-kori_admin` cookie |
| `/session/logout` | POST | none | Drops current session and clears cookie (`204`) |
| `/session/logout-all` | POST | admin | Clears all active sessions and cookie (`204`) |

- **API bearer gate (`KORI_API_TOKEN_FILE`)**: unset keeps `/v1/*` open for local dev/tests; when
  set, fails closed on missing/empty file and requires matching `Authorization: Bearer <token>` ahead
  of method checks.
- **Admin gate (`KORI_ADMIN_TOKEN_FILE`, `KORI_ADMIN_WRITE_TOKEN_FILE`)**: fails closed (`404`) when
  neither token file exists; write-token-only deployments open gated GETs as well as
  `PUT /admin/overrides`. Token files are `stat`-cached (instant rotation detection) and compared via
  fixed-32-byte SHA-256 constant-time equality.
- **Sessions & rate limiting (`DEC-29`)**: `__Host-kori_admin` (`HttpOnly; Secure; SameSite=Strict;
  Path=/`) lives 7 days (`604800` s) for read scope and 12 hours (`43200` s) for write scope. Both
  scopes store the active token's SHA-256 digest, so replacing a token file revokes existing sessions
  immediately without a restart. Auth failures (login and invalid Bearer) are tracked **per real
  client IP** (`CF-Connecting-IP` / `X-Forwarded-For` when `trust_proxy_headers` is effective, else
  peer IP), checked **before** credential comparison (5 failures / 5 min -> `429`), with a bounded
  progressive tarpit and rate-limited `stderr` audit logging.

`/admin/log` query parameters: `limit` (1–200, default 50), `offset`, `route`, `status_class`
(`2xx`/`4xx`/`5xx`), `reason` (token or `none`), `stream` (`true`/`false`), `since` (RFC 3339), and
`alias`.

## Repository layout

```
apps/api/src/kori.nim       composition root, qummy transport bridge, signal/drain loop
apps/api/src/korilib/       7 acyclic internal modules (types, json_util, config, log_store, router, upstream, admin)
apps/api/src/generated/     committed version.nim and embedded dashboard static_files.nim
apps/api/Dockerfile         pinned multi-stage build with ELF hardening flags
apps/web/                   TypeScript + Vite dashboard source and committed dist/
acceptance/                 a1-a28 end-to-end harness, lib.sh, stub.py, selftest.sh
ops/                        deploy, rollback, smoke, preflight, contract-check, Caddy/systemd/env/webhook templates
tests/                      Nim unit tests (test_kori.nim) and 7 ops dry-run suites
tools/                      gen-static.sh, gen-version.sh, phase2-metrics.sh
task                        single entry point for local checks and releases
docs/                       ARCHITECTURE.md, DECISIONS.md, RUNBOOK.md
```

## Local development

Requires **Nim 2.4.2** (+ OpenSSL dev headers), **jq/curl/python3** (acceptance harness),
**shellcheck** (`./task ops`), and **Node 26 / pnpm 12** (only when editing `apps/web`).

```sh
nimble install -d -y   # installs pinned qummy == 0.14.1 from Nimble registry
nim c -d:release --mm:orc --threads:on --hints:off -o:apps/api/src/kori apps/api/src/kori.nim
umask 077; openssl rand -hex 32 > /tmp/kori-admin.token
KORI_ADMIN_TOKEN_FILE=/tmp/kori-admin.token \
  ./apps/api/src/kori --config ~/.config/kori/kori.json --port 4021 --log /tmp/kori.jsonl
```

CLI flags (`--config` required, `--address`, `--port`, `--log`, `--help`) override `config.json`,
which overrides built-in defaults (`127.0.0.1:8787`). Exit codes: `0` clean, `2` bad config/CLI,
`75` drain timeout with work in flight, `1` other runtime errors.

## Configuration

Config is a mode-`0600` JSON file outside every repository (`ops/etc/config.json.example` is the
placeholder template). Duplicate leg names, invalid `http(s)` URLs, and CRLF/control characters in
credentials or headers are rejected at load.

| Key | Required | Notes |
|---|---|---|
| `listen` | no | `{"host": "127.0.0.1", "port": 8787}`; overridden by `--address`/`--port` |
| `log` | no | `path` (or `--log`), optional `rotate_bytes` (default `0`), `keep` (`1`–`20`, default `2`) |
| `balance` / `systemone_balance` | no | default `false`; `true` enables smooth weighted round-robin on that door |
| `trust_proxy_headers` | no | trust `CF-Connecting-IP`/`X-Forwarded-For` for per-IP auth limits (default `true` on loopback, `false` on `0.0.0.0`; set `true` inside containers behind Caddy) |
| `timeouts` | no | `header_ms_stream_base`, `header_ms_stream_slope_per_kib`, `header_ms_stream_max`, `header_ms_non_stream`, `total_stream_ms`, `max_stream_bytes` |
| `guard` | no | opt-in circuit breaker: `max_usd_per_hour`, `max_usd_per_day`, `max_requests_per_minute` (`0` = off) |
| `prices` | no | USD per million tokens keyed by upstream model id (`"*"` catch-all) |
| `legs[]` | yes | `name`, `base_url`, optional `api_key` / `api_keys[]`, `model`, `headers`, `role` (`primary`/`fallback`), `weight` (`1`–`1000`), `retries` (`0`–`5`), `enabled`, `aliases`, `efforts`, `oauth` |
| `systemone.legs[]` | no | `name`, `base_url`, `model` (required), optional `api_key`, `headers`, `weight`, `enabled` |
| `overrides` | no | managed by `PUT /admin/overrides` (`legs`, `models`, `updated_at`) |

## Quality gates & tests

```sh
./task check                                            # full CI suite locally
./task nim                                              # check, unit tests, static drift, build, selftest
./task ops                                              # shellcheck + 7 ops dry-run suites
./task web && ./task audit                              # dashboard build/drift + pnpm audit
./task secrets                                          # full-history gitleaks scan
KORI_BIN=./apps/api/src/kori sh acceptance/run-all.sh   # all 28 acceptance cases (a1-a28)
```

| Cases | Coverage |
|---|---|
| `a1`–`a9` | Failover, dead socket, deadlines (`DEC-22`), quota `429`, client `4xx` passthrough, mid-stream abort, tool calls, cold start, all-dead `502` |
| `a10`–`a15` | Dashboard GETs, OAuth refresh, model mapping, `/v1/models` + retries + key pool + balancing + `/healthz?deep`, cost/SIGHUP/rotation/`/metrics`, System One door |
| `a16`–`a26` | Admin auth & cookie flags, 16 MiB transport bounds, log write/scan/reopen, billing `402`, header cooldown ladder (`DEC-23`), honest `503`/429 (`DEC-26`), `PUT /admin/overrides` (`DEC-27`), rollback, `systemone_balance` (`DEC-28`) |
| `a27`–`a28` | Raw path-bypass guard, `KORI_API_TOKEN_FILE`, CSP/security headers, `logout-all`, per-IP auth limits, `guard` breaker, stream caps, `1xx`/framing bounds, split SSE usage, keep-alive reuse, graceful ceiling drain (`75`) |

`.github/workflows/ci.yml` runs `Preflight`, `Nim`, `Web`, `Security`, and `Ops` in parallel, gates
them through `Gate`, and then runs `Image: api` (Docker build -> Trivy CVE scan -> GHCR push by
digest -> Cosign keyless sign -> `:sha-<7>` / `:main` tag).

## Deployment (`qouver1`)

`ops/` defines the rootless Podman + Quadlet + Caddy edge contract:

- **Mounts**: `/srv/qouver/apps/kori/etc:/etc/kori:rw,Z` (config + OAuth write-back),
  `/srv/qouver/apps/kori/logs:/var/log/kori:rw,Z`, and
  `/srv/qouver/apps/kori/auth:/etc/kori-auth:ro,Z` (mode-`0600` `admin.token`, `api.token`, optional
  `admin-write.token` isolated read-only from runtime writes).
- **Host env (`/srv/qouver/apps/kori/env/kori-prod.env`, `0600`)**: `KORI_EDGE_TOKEN`,
  `KORI_EDGE_URL`, `KORI_DASH_URL`, `KORI_ADMIN_TOKEN_FILE=/etc/kori-auth/admin.token`, and
  `KORI_API_TOKEN_FILE=/etc/kori-auth/api.token` (see [`ops/env/kori-prod.env.example`](ops/env/kori-prod.env.example)).
- **Edge (`ops/caddy/Caddyfile.kori.example`)**: explicit path allowlists (`@allowed_ai`,
  `@allowed_dash`), raw `{http.request.orig_uri}` guard, private per-zone Cloudflare AOP mTLS
  (`import cf_aop`), `import security`, and static-only compression on `dash.qouver.com`.
- **Probes**: `deploy-vps.sh` gates deploys on `/healthz` + `smoke.sh` (auto-rollback to `:prev` on
  failure); `kori-readyz.timer` probes `/healthz` every 5 minutes and alerts via `OnFailure=alert@`.

## Documentation

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — module boundaries, request lifecycle, runtime/perf internals, and "Not built" scope.
- [`docs/DECISIONS.md`](docs/DECISIONS.md) — numbered architectural decision records (`DEC-1`–`DEC-29`).
- [`docs/RUNBOOK.md`](docs/RUNBOOK.md) — PR/release workflow, backups, auth token rotation, smoke/deploy log debugging, and phase-2 metrics.
- [`SECURITY.md`](SECURITY.md) — private vulnerability reporting and security scope.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — local workflow, gates, and PR rules.

## License

MIT. See [`LICENSE`](LICENSE).
