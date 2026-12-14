# Core constants, data types, and request helpers shared across kori modules.

import std/[asyncdispatch, asyncnet, hashes, json, net, options, tables]

import qummy

import ../generated/static_files
import ../generated/version
export version

const
  ## Stamped by config.nims from `git rev-parse --short HEAD`; "dev" when git is
  ## not available, so /healthz never claims a revision it does not have.
  KoriRevision* {.strdefine.} = "dev"

  DefaultHost* = "127.0.0.1"
  DefaultPort* = 8787

  LogFileMode* = 0o640
  ## The cap on a caller's body, enforced by the HTTP layer before a byte is
  ## buffered: a declared Content-Length over it is a 413 on the framing check.
  ## An unauthenticated POST over it never reaches a handler and never allocates.
  ##
  ## The size is set by what a coding agent actually sends, not by the worst case.
  ## A 200k-token chat request is under 1 MB, but an agent session rewrites its
  ## whole history on every turn, so the body grows monotonically and passes 8 MiB
  ## long before the context limit does: opencode was refused at 8,581,130 bytes
  ## (8.18 MiB) on 2026-12-01, which is what the old 8 MiB cap rejected. 16 MiB is
  ## twice that measured body, so one agent session has room to double before a
  ## restart, and it stays inside the memory the unit gives this process.
  ##
  ## The number has to be read together with `MemoryMax`: reading a body and
  ## forwarding it cost ~15x its size in RSS on the production binary before the
  ## per-frame copies were removed (measured on qouver1 over 1 to 7 MiB, linear,
  ## and the pages are not returned to the OS afterwards); with one body buffer it
  ## is ~10x, so 16 MiB is ~160 MB of peak, and `ops/systemd/kori-api.container`
  ## carries the 1G ceiling that keeps several of those in flight from being an OOM
  ## kill. Raising this without that ceiling is how the old 32 MiB cap turned one
  ## 30 MiB login body into ~190 MB of RSS against a 512M budget (SEC-1).
  MaxRequestBytes* = 16_777_216
  MaxHeaderBytes* = 65_536
  ## Bounds the *answer* read from an upstream, not a caller's body.
  MaxBodyBytes* = 67_108_864
  ## How long a caller may stall inside its header block before the transport closes
  ## the connection (SEC-2, A17b).
  ReadTimeoutMs* = 30_000

  # SPEC §3b.1. Every number is a deadline this binary enforces itself.
  ConnectDeadlineMs* = 2_000
  TlsDeadlineMs* = 3_000
  ## The floor of the streaming first-byte deadline, and its cap. A provider's
  ## first byte takes longer the more prompt it was handed: measured on
  ## commandcode, p90 was 20.8 s on 50k-token prompts against 15 s on short ones,
  ## so a fixed number fails a healthy leg nine times a day and walks real traffic
  ## to the fallback. The cap matters more than the slope: without it a
  ## pathological body buys a five-minute failover window.
  HeaderDeadlineStreamMs* = 15_000
  HeaderDeadlineStreamMaxMs* = 60_000
  ## Each KiB of outbound body buys this much extra budget. 100 lands a 50k-token
  ## prompt (~200 KiB) near 35 s; 1 ms/KiB would have bought 200 ms and fixed
  ## nothing. Re-measure at two prompt sizes before changing it.
  HeaderDeadlineStreamPerKiBMs* = 100
  HeaderDeadlineNonStreamMs* = 90_000
  ChunkIdleMs* = 120_000
  TotalNonStreamMs* = 300_000
  TotalStreamMs* = 600_000        ## 10 min default ceiling for streaming responses (UP-01)
  MaxStreamBytes* = 67_108_864    ## 64 MiB default byte cap for streaming responses (UP-01)

  # Slice 6. A container stop is a SIGTERM and podman waits 10 s before it
  # escalates to SIGKILL, so the listener closes at once, the requests already in
  # flight get this budget, and the process exits 0 inside that window.
  ShutdownDrainMs* = 5_000
  ShutdownPollMs* = 20

  # Transport bounds. Each replaces something the previous transport did not limit.
  ## In-flight ceiling: a worker is parked for the whole life of its request.
  ## Measured 66 threads and 11.7 MB RSS idle, against the unit's PidsLimit=128.
  WorkerThreads* = 64
  ## Waiting requests past the ceiling. Above this the caller gets a 503 instead of
  ## another body held in the heap.
  MaxQueuedRequests* = 4 * WorkerThreads
  ## Reserves 8 worker slots for /healthz and /admin/* (UP-01).
  ProxyInFlightCap* = WorkerThreads - 8
  ## Whole-body deadline: 16 MiB in 60 s is about 2 Mbit/s.
  BodyTimeoutS* = 60.0
  ## Keep-alive, above Caddy's idle so a scrape reuses the connection.
  IdleTimeoutS* = 60.0
  ## A caller that stopped reading. Same order as the file-transfer deadline.
  WriteTimeoutS* = 300.0
  ## Outlives ShutdownDrainMs so the last answer still flushes. With the transport's
  ## one second of worker join the whole stop stays under podman's 15 s.
  TransportDrainS* = 6.0

  # SPEC §4: the token call gets its own budget on top of connect and TLS, so a
  # hung token endpoint is a refresh timeout and never a slow provider.
  RefreshDeadlineMs* = 5_000
  DefaultRefreshSkewS* = 60

  # SPEC §3.1 and §3.2.
  AvailabilityCooldownS* = 60.0
  CapacityCooldownS* = 900.0

  # DEC-23. A provider that stops sending headers usually blinks rather than dies:
  # measured on qouver1 2026-11-16..24, 590 header timeouts, and 90 of the 99
  # instant 502s fell within 90 s of one, because a flat 60 s skip turned a
  # second-long hiccup into a minute with no leg to dial. The first header timeout
  # therefore cools for the header window that failure just waited, clamped to this
  # floor and AvailabilityCooldownS, and each repeat doubles it inside that clamp.
  # A 15 s window therefore starts at 15 s and a 90 s window starts at the 60 s cap:
  # a rung shorter than the window it followed would send a probe that is dearer
  # than the cooldown it ends, and the next caller pays the difference.
  HeaderTimeoutCooldownS* = 5.0
  ## DEC-26. A header-timeout rung exists to stop the walk re-probing a dead leg
  ## more often than the window it just paid for. With one enabled leg there is no
  ## other leg to protect, so the rung only decides how long the caller is told to
  ## wait: 15 s, the streaming window's own floor, and no higher.
  SingleLegHeaderMaxMs* = 15_000
  ## DEC-26. A capacity failure keeps its 900 s in every shape, but an upstream
  ## that names its own Retry-After is believed between these bounds.
  CapacityRetryAfterMinS* = 60.0
  ## DEC-26. A plain 429 is a rate limit, not a spent balance: cool briefly and try
  ## the next leg. A provider that names no number gets the default.
  RateLimitRetryAfterMinS* = 5.0
  RateLimitRetryAfterMaxS* = 120.0
  RateLimitDefaultS* = 30.0

  # Item 5. A leg gets `retries` more dials before it is classed as failed and the
  # walk moves on, with a doubling pause between them. The pause is capped so one
  # leg can never spend the whole request budget waiting: 200, 400, 800, 1600 then
  # 2000 ms at the ceiling, which is 5 s for the five retries this ceiling allows.
  # The default is 0: an operator turns retries on per leg, so 0.6.1 behaviour is
  # unchanged for every config that does not name the key.
  RetryBaseMs* = 200
  RetryCeilingMs* = 2_000
  MaxRetriesPerLeg* = 5

  # DEC-11 (supersedes DEC-8): a weight is a small integer, not a percentage and
  # not a float, so a config cannot ask for a share that has no defined rounding.
  MaxWeight* = 1_000

  ## Item 4. A 404 whose body says the model does not exist is a dead route on
  ## that leg, not a caller error, and only when the alias table named the id:
  ## a caller that sent a provider id kori never touched keeps its own 404.
  TokenModelGone* = "model_gone"

  LatencyRingSize* = 50
  RecentLimit* = 10
  FailoverEventLimit* = 20

  # Slice 4 cache policy. Only /assets/ names are content-hashed, so only those
  # may be immutable; the fonts keep their names across a font upgrade, and the
  # four pages must never be served stale after a deploy.
  StaticAssetCache* = "public, max-age=31536000, immutable"
  StaticFontCache* = "public, max-age=86400"
  StaticNoStore* = "no-store"

  # DEC-20, the admin gate. The token is one shared secret in its own file, never a
  # config key and never a command-line argument, so it cannot leak through
  # /admin/config, `ps` or a shell history. The path is fixed here only as a
  # default: the host points KORI_ADMIN_TOKEN_FILE at wherever it keeps the file.
  DefaultAdminTokenFile* = "/etc/kori/admin.token"
  AdminTokenEnv* = "KORI_ADMIN_TOKEN_FILE"
  ## DEC-27. The write surface has its own token file. A read deployment keeps no
  ## write token at all, and then every write answers the same 404 the read gate
  ## answers without a token: an unconfigured host does not advertise the surface.
  DefaultAdminWriteTokenFile* = "/etc/kori/admin-write.token"
  AdminWriteTokenEnv* = "KORI_ADMIN_WRITE_TOKEN_FILE"
  ## Optional bearer gate for /v1/*: unset or empty keeps /v1/* open (local dev
  ## and acceptance runs); when set, every /v1/* request fails closed on missing,
  ## unreadable or empty files and requires a matching Authorization: Bearer.
  ApiTokenEnv* = "KORI_API_TOKEN_FILE"
  ## A write session is short on purpose: it can switch a provider off, and the
  ## read cookie already lives for thirty days.
  AdminWriteSessionTtlS* = 43_200.0
  AdminCookieName* = "kori_admin"
  ## 32 random bytes, base64url, unpadded: 43 characters of URL-safe alphabet, so
  ## the value needs no quoting in a cookie and carries no `=`.
  AdminSessionBytes* = 32
  ## Thirty days, the owner's call: one paste of the token covers a working month.
  ## The cost is that a stolen cookie, not just a copied token, stays useful that
  ## long, so a suspected leak means rotating the token and restarting kori-api.
  AdminSessionTtlS* = 2_592_000.0
  ## A restart invalidates every session, and the cap is what stops a caller that
  ## keeps logging in from growing the table without bound.
  MaxAdminSessions* = 256
  ## Five failed logins in five minutes, counted globally: behind Caddy every
  ## request arrives from one address, so a per-IP window would be one window.
  ## DEC-21: the window throttles the *failed* attempt. A correct token is
  ## compared first and always gets its session, because the surface is reachable
  ## unauthenticated and a window that refused the credential let anyone lock the
  ## owner out with five wrong tokens every five minutes.
  MaxAdminLoginFailures* = 5
  AdminLoginWindowS* = 300.0
  MaxTrackedIps* = 4096           ## bounded per-IP auth failure map (AU-02)
  MaxTarpitInFlight* = 8          ## cap concurrent progressive auth delays (AU-02)
  ## A login body is two short strings. The HTTP layer has already read the body by the
  ## time the handler runs, so this cap does not limit the read; it stops an oversized
  ## body from reaching parseJson. The gateway's own body limit bounds the read.
  MaxLoginBodyBytes* = 8_192

  # The seven failure classes plus the one log-only value (§3.1, §5.1).
  TokenAuth401* = "auth_401"
  TokenMissingSession* = "missing_session_id"
  TokenConnRefused* = "conn_refused"
  TokenDialTimeout* = "dial_timeout"
  TokenHeaderTimeout* = "header_timeout"
  TokenUpstream5xx* = "upstream_5xx"
  TokenQuota429* = "quota_429"
  TokenBilling402* = "billing_402"
  ## DEC-26. A 429 whose body is not a quota: a rate limit that may clear in
  ## seconds. It is its own class so it never inherits the 900 s capacity rung.
  TokenRateLimited* = "rate_limited_429"
  TokenMidStreamAbort* = "mid_stream_abort"

  ## The caller hung up before the answer was finished. It is not a leg failure:
  ## the leg was healthy and the stream it produced was the one the caller stopped
  ## reading. It cools nothing, fails over to nothing, and is its own value so a
  ## push of abandoned requests cannot be read as a provider going bad. An
  ## OpenAI-shaped client signals this by closing the socket; there is no separate
  ## cancel frame in SSE, so one name covers it instead of two that nothing could
  ## tell apart.
  TokenCallerFault* = "caller_fault"

  # Log-only values, not failure classes: a request that cannot refresh its
  # credential stops where it is, so nothing is failed over and nothing is cooled
  # (§4). They appear in `failover_reason` and nowhere else.
  TokenRefreshFailed* = "credential_refresh_failed"
  TokenRefreshTimeout* = "refresh_timeout"

  # Item 2. `kori/<alias>` is a gateway name, never a provider id, and the two
  # reasons an alias request can carry are its own.
  AliasPrefix* = "kori/"
  TokenAliasUnmapped* = "alias_unmapped"
  TokenUnknownAlias* = "unknown_alias"
  ## DEC-27. The alias is mapped, and the operator switched it off from the
  ## dashboard. A caller can tell this from a name the config never had.
  TokenAliasDisabled* = "alias_disabled"
  TokenAliasTooLong* = "alias_too_long"

  ## Item 3. The alias is echoed into the request log, so it is bounded far below
  ## MaxRequestBytes: 256 bytes is longer than any real alias and short enough
  ## that one request cannot widen a log line.
  MaxAliasBytes* = 256

  ## The log carries the caller's string with its `kori/` prefix, so the budget
  ## for a log value is the alias limit plus that prefix. A legal 256-byte name
  ## has to survive whole, or its row stops matching its own `?alias=` filter.
  MaxAliasLogBytes* = MaxAliasBytes + AliasPrefix.len

  ## Retention (0.7.0). Rotation is opt-in through `log.rotate_bytes`, because
  ## "append-only" is the promise this file makes to whoever reads it after an
  ## incident: a gateway that silently renames the log it was told to keep is a
  ## worse instrument than one that grows. 0 turns it off, which is the default.
  DefaultLogKeep* = 2
  MaxLogKeep* = 20

  ## Latency buckets for /metrics, in milliseconds, plus the implicit +Inf.
  LatencyBucketsMs* = [50, 100, 250, 500, 1_000, 2_500, 5_000, 10_000, 30_000]

  ## Effort ranks, smallest to largest. A leg lists the values it accepts; a
  ## request above the leg's ceiling is clamped DOWN to the highest value the leg
  ## still accepts, and never up, because spending more than the caller asked for
  ## is a cost decision nobody made. A value outside this table is not ranked and
  ## is forwarded untouched: kori does not invent a position for a name it does
  ## not know, and the leg's own validation is the authority on it.
  EffortRanks* = ["minimal", "none", "low", "medium", "high", "xhigh", "max"]

  ## Every leg skipped for effort is a client error with a body that names the
  ## value, the same shape `unknown_alias` uses: the caller can fix it.
  TokenEffortUnsupported* = "effort_unsupported"
  TokenBudgetExceeded* = "budget_exceeded"

  ## D8: a page is a tail, never the whole file. 5,000 lines is the scan budget.
  LogScanBudget* = 5000
  LogTailBlock* = 8192
  MaxLogScanBytes* = 8_388_608    ## 8 MiB byte scan cap for readLogTail (AU-05)

  ## The row projection. `alias`, `effort_clamped` and `cost_usd` are last and are
  ## only there when the line carries them: a request that named a provider id,
  ## never clamped and ran on an unpriced model has none of the three, and the page
  ## shows that absence rather than inventing an empty string or a zero.
  LogRowKeys* = ["ts", "route", "status", "latency_ms", "tokens_in",
                 "tokens_out", "failover_from", "failover_reason", "stream",
                 "alias", "effort_clamped", "cost_usd", "prompt_kib",
                 "header_ms", "legs_cooling", "retry_after_s"]

  OptionalLogKeys* = ["alias", "effort_clamped", "cost_usd", "prompt_kib",
                      "header_ms", "legs_cooling", "retry_after_s"]

type
  CliError* = object of CatchableError
  ConfigError* = object of CatchableError

  LegRole* = enum
    lrPrimary = "primary"
    lrFallback = "fallback"

  Oauth* = object
    ## SPEC §4. The endpoint and the client identity are data: nothing here is a
    ## vendor URL this binary assumes. A leg without this block keeps api_key.
    tokenUrl*: string
    clientId*: string
    clientSecret*: string
    refreshToken*: string
    accessToken*: string
    expiresAt*: float           ## epoch seconds, 0 when the config does not say
    refreshSkewSeconds*: int

  Leg* = object
    name*: string
    baseUrl*: string
    apiKey*: string
    apiKeys*: seq[string]      ## the pool; `api_key` is a pool of one when this is empty
    model*: string
    hasModel*: bool          ## `model` came from the config, so it is sent upstream
    headers*: seq[(string, string)]
    role*: LegRole
    weight*: int
    retries*: int              ## extra dials on this leg before it is classed failed
    oauth*: Oauth
    hasOauth*: bool
    enabled*: bool             ## effective: the file's value after `overrides.legs`
    enabledFile*: bool         ## the leg's own `enabled`, before any override
    aliases*: Table[string, string]  ## `kori/<alias>` -> this leg's provider id
    efforts*: seq[string]      ## the reasoning_effort values this leg accepts
    hasEfforts*: bool          ## `efforts` came from the config, so the ceiling applies

  Price* = object
    ## USD per million tokens, both directions. A model with no entry costs
    ## nothing to record: the log leaves `cost_usd` out rather than printing 0,
    ## because "not priced" and "free" are different facts.
    usdIn*: float
    usdOut*: float

  SystemoneLeg* = object
    ## DEC-19. A System One endpoint is not a chat leg and never enters the chat
    ## walk: it answers a decision, not a completion. It keeps its own ordered
    ## list, cooldowns and counters, and the same one-line log.
    name*: string
    baseUrl*: string
    apiKey*: string
    model*: string            ## the provider id sent upstream; "" forwards the caller's
    headers*: seq[(string, string)]
    weight*: int              ## DEC-28: its share of the pick when `systemone_balance` is on
    enabled*: bool

  GuardConfig* = object
    maxUsdPerHour*: float
    maxUsdPerDay*: float
    maxRequestsPerMinute*: int

  GuardSample* = object
    at*: float
    costUsd*: float

  PooledConn* = object
    socket*: AsyncSocket
    expiresAt*: float

  Config* = object
    listenHost*: string
    listenPort*: int
    logPath*: string
    logRotateBytes*: int64   ## 0 keeps the single append-only file, which is the default
    logKeep*: int            ## rotated files kept beside the live one
    balance*: bool
    ## DEC-28. Its own switch, default false: turning the chat door's balancing on
    ## must not re-order System One traffic underneath the operator.
    systemoneBalance*: bool
    legs*: seq[Leg]
    prices*: Table[string, Price]  ## by model id, plus "*" for the fallback
    systemone*: seq[SystemoneLeg]  ## `POST /v1/systemone` upstreams, in config order
    # DEC-26. The streaming header deadline is a rule, and its three numbers are
    # data: an operator tunes them from the config, not from a rebuild.
    headerStreamBaseMs*: int
    headerStreamPerKiBMs*: int
    headerStreamMaxMs*: int
    headerNonStreamMs*: int
    totalStreamMs*: int
    maxStreamBytes*: int
    guard*: GuardConfig
    trustProxyHeaders*: bool
    hasTrustProxyHeaders*: bool
    # DEC-27. The dashboard's switches, kept in their own block so the leg objects
    # (and every credential byte among them) are never rewritten by a toggle.
    overridesLegs*: Table[string, bool]
    overridesModels*: Table[string, bool]
    overridesUpdatedAt*: string

  CliOptions* = object
    configPath*: string
    address*: string
    port*: int
    logPath*: string
    hasAddress*: bool
    hasPort*: bool
    hasLog*: bool
    help*: bool

  RequestLog* = object
    fd*: cint
    path*: string
    rotateBytes*: int64
    keep*: int
    bytes*: int64            ## what this process has written to the live file
    justRotated*: bool       ## set for the append that opened a fresh file
    failing*: bool           ## the last append failed; one stderr line per outage

  LegRuntime* = object
    attempted*: bool
    coolingUntil*: float        ## epoch seconds, 0 when the leg is not cooling
    probeInFlight*: bool        ## one half-open probe at a time
    lastFailureClass*: string
    lastFailureAt*: string
    lastSuccessAt*: string
    servedInWindow*: int
    failedInWindow*: int
    ## DEC-23: how many header timeouts came in a row without a served request,
    ## which is what the 5 s ladder doubles on. Any success resets it.
    headerTimeouts*: int
    latencies*: seq[int]
    ## Key pool state (P1). `keyIndex` is the pool entry in use; a dead key is
    ## skipped by `keyCooling` until its own cooldown expires. Only the index is
    ## observable, never the key.
    keyIndex*: int
    keyCooling*: seq[float]     ## epoch seconds per pool entry, 0 when live
    ## DEC-11: smooth weighted round-robin credit, never negative.
    weightCurrent*: int

  SystemoneRuntime* = object
    ## DEC-19. The same two facts the chat router keeps per leg, minus the things
    ## only a chat walk needs: no cursor, no key pool. DEC-28 adds the weighted
    ## pick's credit, because `balance` now selects the first System One leg.
    attempted*: bool
    coolingUntil*: float
    probeInFlight*: bool        ## one half-open probe at a time
    lastFailureClass*: string
    lastFailureAt*: string
    lastSuccessAt*: string
    ## DEC-23, the same ladder the chat door keeps: consecutive header timeouts
    ## with no served request in between.
    headerTimeouts*: int
    ## DEC-28: smooth weighted round-robin credit, never negative.
    weightCurrent*: int

  FailoverEvent* = object
    at*: string
    fromRoute*: string
    toRoute*: string
    reason*: string

  AdminScope* = enum
    asRead = "read"
    asWrite = "write"

  AdminSession* = object
    ## DEC-27. The scope and the token that minted the session live beside the
    ## expiry. A write token rotated on disk therefore invalidates its own
    ## sessions on the next request, and a read session can never be upgraded.
    expiresAt*: float
    scope*: AdminScope
    tokenHash*: Hash

  Metrics* = object
    ## Counters /metrics prints. Everything here is already decided elsewhere in
    ## the request path, so this is a tally, never a second source of truth: no
    ## leg state, no cooldown time, nothing that /admin/state also owns.
    requestsByRoute*: Table[string, int]
    logWriteFailures*: int       ## request-log lines that never reached the file
    failoversByReason*: Table[string, int]
    cooldownStarts*: Table[string, int]
    statusClasses*: Table[string, int]
    latency*: seq[int]           ## bucket counts, LatencyBucketsMs.len + 1 for +Inf
    latencySumMs*: float
    latencyCount*: int
    budgetExceededTotal*: int

  RefreshOutcome* = object
    ok*: bool
    timedOut*: bool
    detail*: string             ## for stderr only; never carries a credential

  OauthState* = object
    ## The live credential. `inFlight` is the single-flight latch: one token call
    ## per leg at a time, and every other request waits on that same future.
    accessToken*: string
    refreshToken*: string
    expiresAt*: float
    inFlight*: Future[RefreshOutcome]

  Gateway* = ref object
    # Configuration, listener, and log file handle.
    cfg*: Config
    log*: RequestLog
    startedAt*: string
    listenAddr*: string
    configPath*: string
    configModifiedAt*: string
    credentialRefs*: seq[string]
    logLines*: int
    cli*: CliOptions             ## kept so a reload applies the same precedence
    staticFiles*: Table[string, StaticFile]
    ssl*: SslContext
    # Router runtime, OAuth credentials, and recent failover trail.
    cursor*: int
    legs*: seq[LegRuntime]
    systemone*: seq[SystemoneRuntime]
    oauth*: seq[OauthState]
    events*: seq[FailoverEvent]
    # Window tallies, in-flight drain counter, and Prometheus metrics.
    requests*: int
    inFlight*: int             ## requests being served right now; read by the drain
    proxyInFlight*: int
    activeSockets*: seq[AsyncSocket]
    idleConns*: Table[string, seq[PooledConn]]
    transportMetrics*: proc(): string
    recentLogs*: seq[JsonNode]
    guardSamples*: seq[GuardSample]
    failoverAvailability*: int
    failoverCapacity*: int
    tokensInTotal*: int
    tokensOutTotal*: int
    metrics*: Metrics
    costUsdTotal*: float         ## sum of cost_usd over the window, dollars
    costUsdKnown*: int           ## how many requests carried a priced answer
    reloads*: int                ## SIGHUP reloads that were applied
    lastReloadAt*: string
    lastReloadError*: string
    # DEC-20. The gate's own state, all of it in memory: a restart empties the
    # session table on purpose, and nothing here is written to disk or logged.
    sessions*: Table[string, AdminSession]  ## session id -> expiry, scope, token
    loginFailures*: seq[float]        ## epochs of the read-token failures in the window
    loginFailuresByIp*: Table[string, seq[float]]
    tarpitInFlight*: int
    authAuditLastLog*: float
    authAuditSuppressed*: int
    # DEC-27. What the write surface has done since the process started. Counters
    # only: no token, no session id, no config value a caller sent.
    adminWrites*: int
    lastAdminWriteAt*: string
    lastAdminWriteAction*: string

  RecvKind* = enum
    rkData, rkEof, rkTruncated, rkTimeout, rkError

  RecvOut* = object
    kind*: RecvKind
    data*: string

  BodyMode* = enum
    bmLength, bmChunked, bmEof

  UpstreamReader* = ref object
    socket*: AsyncSocket
    buf*: string
    mode*: BodyMode
    remaining*: int          ## bmLength bytes still owed
    chunkRemaining*: int     ## bmChunked bytes left in the current chunk
    needCrlf*: bool          ## a chunk's trailing CRLF is still unread
    finished*: bool

  AttemptKind* = enum
    akFailed,       ## the leg produced no usable response; fail over
    akServed,       ## a response was delivered to the caller
    akAborted,      ## a response died after the caller saw it (§5.3)
    akPassthrough,  ## a client error returned unchanged (§3.3)
    akTerminal      ## headers arrived, no body, no failover (§3b.2)

  AttemptOutcome* = object
    kind*: AttemptKind
    status*: int
    reason*: string
    tokensIn*: Option[int]
    tokensOut*: Option[int]
    headerWindowMs*: int      ## the header deadline this attempt actually waited
    headerMs*: int            ## ms from body sent to first response byte, -1 unknown
    retryAfterS*: int         ## upstream Retry-After, -1 when absent or not a number
    passthroughBody*: string  ## a 429 body kept so the last leg can return it honestly

  Chain* = object
    firstFrom*: string
    firstReason*: string
    lastReason*: string
    availability*: bool
    capacity*: bool

  # The transport's request object, aliased so kori's `Request` below can keep the
  # name every handler already reads.
  QummyRequest* = qummy.Request

  # A request as kori sees it. The body stays in `wire` (the transport's object) and
  # is read through it, so twenty async frames still share one buffer. The small
  # fields are copied once per request. `bodyOverride` holds bytes a leg is sent
  # instead of the caller's (R10 usage key, model rewrite).
  Request* = object
    wire*: QummyRequest
    httpMethod*: string
    path*: string
    query*: string
    remoteIp*: string
    headers*: HttpHeaders
    bodyOverride*: string
    hasOverride*: bool
    onRespond*: proc(status: int, headers: HttpHeaders, body: string)

  # One ref, so an async frame copies a pointer instead of the request's strings.
  Caller* = ref Request

  ChatFacts* = object
    ## The three top-level scalars the walk needs before a leg is dialled: the model
    ## name, the effort dial and whether the caller asked for a stream. One parse
    ## answers all three; the three separate `parseJson` calls this replaces built
    ## the same tree three times (71 ms against 22 ms on an 8.58 MB body).
    model*: string
    effort*: string
    stream*: bool
    hasStreamOptions*: bool

  EffortDecision* = object
    ## What one leg should do with the caller's effort. `skip` means the leg cannot
    ## serve this value at any level below it, so the walk moves on without a dial
    ## and without a cooldown, exactly as an unmapped alias does.
    sent*: string
    clamped*: bool
    skip*: bool

  LogFilter* = object
    route*: string
    hasRoute*: bool
    alias*: string
    hasAlias*: bool
    statusClass*: int        ## 0 absent, else 2, 4 or 5
    reason*: string
    hasReason*: bool
    stream*: int             ## -1 absent, 0 false, 1 true
    sinceEpoch*: float
    hasSince*: bool

  TailPage* = object
    exists*: bool
    bytes*: int64
    lines*: int
    rows*: seq[JsonNode]
    linesScanned*: int
    budgetExhausted*: bool
    reachedBeginning*: bool
    moreOlder*: bool
    oldestReadAt*: string
    offset*: int
    limit*: int

  AdminGate* = enum
    agOk,        ## a credential was presented and it is the one in the file
    agNoToken,   ## no token configured: the gated surface answers 404
    agDenied     ## a token exists and this request does not have it

  AdminWriteGate* = enum
    awOk,        ## the write token, as a bearer or as a write session
    awNoToken,   ## no write token file: the surface answers 404
    awDenied,    ## no credential that authenticates anything
    awForbidden, ## authenticated with the read credential: wrong scope
    awCsrf       ## a write session without the X-Kori-Write header

  JsonSpan* = object
    found*: bool
    valueStart*: int
    valueEnd*: int

template body*(request: Request): string =
  ## The bytes a leg is sent. A template, so reading it never copies 8 MiB. `wire` is
  ## nil in the unit tests.
  (if request.hasOverride: request.bodyOverride
   elif request.wire != nil: request.wire.body
   else: "")

template body*(request: Caller): string = body(request[])

proc withBody*(request: Caller, body: sink string): Caller =
  ## The same request carrying different bytes for the legs. `sink` keeps the new body
  ## from being copied again.
  new(result)
  result[] = request[]
  result.bodyOverride = body
  result.hasOverride = true

proc asCaller*(request: sink Request): Caller =
  ## Puts the request behind one ref. The body stays in the transport's buffer.
  new(result)
  result[] = request
