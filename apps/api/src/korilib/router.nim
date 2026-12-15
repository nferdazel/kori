# Pricing, Prometheus metrics, timestamps, gateway construction, routing,
# failure classification, effort/alias helpers, and latency ring statistics.

import std/[algorithm, net, options, strutils, tables, times]
when defined(ssl):
  import std/openssl

import ../generated/static_files
import ./types
import ./json_util
import ./config

# ------------------------------------------------------------------- pricing ---

proc priceFor*(cfg: Config, model: string): Option[Price] =
  ## The model that answered, then the catch-all. A model the config does not
  ## price has no cost, which is a different fact from a cost of zero.
  if cfg.prices.hasKey(model):
    return some(cfg.prices[model])
  if cfg.prices.hasKey("*"):
    return some(cfg.prices["*"])
  none(Price)

proc requestCost*(cfg: Config, model: string, tokensIn,
                  tokensOut: Option[int]): Option[float] =
  ## USD for one request, from the provider's own counts only. A leg that
  ## reported no tokens yields no cost: an estimate invented here would end up in
  ## a monthly total nobody can reconcile.
  let price = priceFor(cfg, model)
  if price.isNone:
    return none(float)
  var total = 0.0
  var known = false
  if tokensIn.isSome:
    total += tokensIn.get.float * price.get.usdIn / 1_000_000.0
    known = true
  if tokensOut.isSome:
    total += tokensOut.get.float * price.get.usdOut / 1_000_000.0
    known = true
  if not known:
    return none(float)
  some(total)

# ------------------------------------------------------------------- metrics ---

proc promEscape*(value: string): string =
  ## The exposition format's own escaping for a label value: backslash, quote and
  ## newline. A route name comes from the config, but the config is not trusted to
  ## keep a text format parseable.
  for ch in value:
    case ch
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\n': result.add "\\n"
    else: result.add ch

proc bucketIndex(latencyMs: int): int =
  ## The first bucket whose ceiling covers this sample; the last slot is +Inf.
  for index, ceiling in LatencyBucketsMs:
    if latencyMs <= ceiling:
      return index
  LatencyBucketsMs.len

proc recordMetrics*(metrics: var Metrics, route: string, status: int,
                    latencyMs: int, failoverReason: string) =
  metrics.requestsByRoute.mgetOrPut(route, 0).inc
  let class = $((status div 100)) & "xx"
  metrics.statusClasses.mgetOrPut(class, 0).inc
  metrics.latency[bucketIndex(latencyMs)].inc
  metrics.latencySumMs += latencyMs.float
  metrics.latencyCount.inc
  # `failover_reason` is empty on a request that never failed over, and that
  # emptiness is not a reason: only a named reason becomes a series.
  if failoverReason.len > 0:
    metrics.failoversByReason.mgetOrPut(failoverReason, 0).inc

proc metricsText*(gateway: Gateway): string =
  ## Prometheus text exposition, type `prometheus`. Plain text and no library:
  ## the numbers are already tallied by the request path, so this proc only
  ## renders them. Labels are escaped as the format requires.
  var text = ""
  text.add "# HELP kori_requests_total Requests answered, by route.\n"
  text.add "# TYPE kori_requests_total counter\n"
  for route in gateway.metrics.requestsByRoute.keys:
    text.add "kori_requests_total{route=\"" & promEscape(route) & "\"} " &
            $gateway.metrics.requestsByRoute[route] & "\n"
  text.add "# HELP kori_responses_total Requests answered, by status class.\n"
  text.add "# TYPE kori_responses_total counter\n"
  for class in ["2xx", "4xx", "5xx"]:
    if gateway.metrics.statusClasses.hasKey(class):
      text.add "kori_responses_total{class=\"" & class & "\"} " &
              $gateway.metrics.statusClasses[class] & "\n"
  text.add "# HELP kori_failovers_total Failovers, by the reason the walk recorded.\n"
  text.add "# TYPE kori_failovers_total counter\n"
  for reason in gateway.metrics.failoversByReason.keys:
    text.add "kori_failovers_total{reason=\"" & promEscape(reason) & "\"} " &
            $gateway.metrics.failoversByReason[reason] & "\n"
  text.add "# HELP kori_route_cooldowns_total Cooldowns started on a route.\n"
  text.add "# TYPE kori_route_cooldowns_total counter\n"
  for route in gateway.metrics.cooldownStarts.keys:
    text.add "kori_route_cooldowns_total{route=\"" & promEscape(route) & "\"} " &
            $gateway.metrics.cooldownStarts[route] & "\n"
  text.add "# HELP kori_route_cooling Whether a route is cooling right now (1) or not (0).\n"
  text.add "# TYPE kori_route_cooling gauge\n"
  for index, leg in gateway.cfg.legs:
    let cooling = if gateway.legs[index].coolingUntil > epochTime(): 1 else: 0
    text.add "kori_route_cooling{route=\"" & promEscape(leg.name) & "\"} " &
            $cooling & "\n"
  # DEC-19: a System One leg is a route too, and a gauge that hid it would make a
  # cooling door look healthy. Names are the config's, so an operator who reuses a
  # name across the two doors merges two series on purpose.
  for index, leg in gateway.cfg.systemone:
    let cooling = if gateway.systemone[index].coolingUntil > epochTime(): 1 else: 0
    text.add "kori_route_cooling{route=\"" & promEscape(leg.name) & "\"} " &
            $cooling & "\n"
  text.add "# HELP kori_request_duration_ms Request latency in milliseconds.\n"
  text.add "# TYPE kori_request_duration_ms histogram\n"
  var cumulative = 0
  for index, ceiling in LatencyBucketsMs:
    cumulative += gateway.metrics.latency[index]
    text.add "kori_request_duration_ms_bucket{le=\"" & $ceiling & "\"} " &
            $cumulative & "\n"
  cumulative += gateway.metrics.latency[LatencyBucketsMs.len]
  text.add "kori_request_duration_ms_bucket{le=\"+Inf\"} " & $cumulative & "\n"
  text.add "kori_request_duration_ms_sum " & formatFloat(gateway.metrics.latencySumMs,
                                                        ffDecimal, 3) & "\n"
  text.add "kori_request_duration_ms_count " & $gateway.metrics.latencyCount & "\n"
  text.add "# HELP kori_cost_usd_total Cost of priced requests in this window, USD.\n"
  text.add "# TYPE kori_cost_usd_total counter\n"
  text.add "kori_cost_usd_total " & jsonUsd6(gateway.costUsdTotal) & "\n"
  text.add "# HELP kori_budget_exceeded_total Requests rejected by the spend or RPM guard.\n"
  text.add "# TYPE kori_budget_exceeded_total counter\n"
  text.add "kori_budget_exceeded_total " & $gateway.metrics.budgetExceededTotal & "\n"
  text.add "# HELP kori_reloads_total Config reloads applied from SIGHUP.\n"
  text.add "# TYPE kori_reloads_total counter\n"
  text.add "kori_reloads_total " & $gateway.reloads & "\n"
  # The gateway keeps serving when the log cannot be written, so a lost request
  # line is invisible everywhere else. This counter is the only signal that the
  # artifact the whole gateway exists to produce stopped arriving.
  text.add "# HELP kori_log_write_failures_total Request-log lines that never reached the file.\n"
  text.add "# TYPE kori_log_write_failures_total counter\n"
  text.add "kori_log_write_failures_total " & $gateway.metrics.logWriteFailures & "\n"
  text.add "# HELP kori_info Build information, always 1.\n"
  text.add "# TYPE kori_info gauge\n"
  text.add "kori_info{version=\"" & promEscape(KoriVersion) & "\",revision=\"" &
          promEscape(KoriRevision) & "\"} 1\n"
  if gateway.transportMetrics != nil:
    let extra = gateway.transportMetrics()
    if extra.len > 0:
      text.add extra
      if not extra.endsWith("\n"):
        text.add "\n"
  text

# --------------------------------------------------------------------- time ---

proc rfc3339*(moment: DateTime): string =
  moment.format("yyyy-MM-dd'T'HH:mm:sszzz")

proc nowStamp*(): string =
  rfc3339(now())

proc stampAt*(epochSeconds: float): string =
  rfc3339(fromUnix(int64(epochSeconds)).local)

proc newUpstreamSslContext*(): SslContext =
  ## One context for the process. `CVerifyPeer` with the built-in certificate
  ## list, minimum TLS 1.2 enforced fail-closed, and client session caching enabled.
  result = newContext(verifyMode = CVerifyPeer)
  when defined(ssl):
    const
      SslCtrlSetMinProtoVersion = 123.cint
      Tls12Version = 0x0303.clong
      SslSessCacheClient = 0x0001.clong
      LibreSslVersionNum = 0x20000000'u
      # Real OpenSSL/LibreSSL option bits (std/openssl wrongly labels 0x08000000 = NO_TLSv1_2 as NO_TLSv1_1).
      NoSslV2 = 0x01000000.clong
      NoSslV3 = 0x02000000.clong
      NoTlsV1 = 0x04000000.clong
      NoTlsV1_1 = 0x10000000.clong
      NoLegacyTls = NoSslV2 or NoSslV3 or NoTlsV1 or NoTlsV1_1
      RequiredNoLegacy = NoSslV3 or NoTlsV1 or NoTlsV1_1
    if SSL_CTX_ctrl(result.context, SslCtrlSetMinProtoVersion, Tls12Version, nil) == 0:
      if getOpenSSLVersion().uint == LibreSslVersionNum:
        let opts = SSL_CTX_ctrl(result.context, SSL_CTRL_OPTIONS, NoLegacyTls, nil)
        if (opts and RequiredNoLegacy) != RequiredNoLegacy:
          raise newException(SslError, "failed to disable legacy TLS versions")
      else:
        raise newException(SslError, "failed to enforce minimum TLS 1.2")
    discard SSL_CTX_ctrl(result.context, SSL_CTRL_SET_SESS_CACHE_MODE,
                         SslSessCacheClient, nil)

# ------------------------------------------------------------------- router ---

proc newGateway*(cfg: Config, log: RequestLog,
                 listenAddr: string): Gateway =
  result = Gateway(cfg: cfg, log: log, startedAt: nowStamp(),
                   listenAddr: listenAddr, cursor: -1,
                   ssl: newUpstreamSslContext(),
                   legs: newSeq[LegRuntime](cfg.legs.len),
                   systemone: newSeq[SystemoneRuntime](cfg.systemone.len),
                   oauth: newSeq[OauthState](cfg.legs.len),
                   idleConns: initTable[string, seq[PooledConn]](),
                   metrics: Metrics(latency: newSeq[int](LatencyBucketsMs.len + 1),
                                    requestsByRoute: initTable[string, int](),
                                    failoversByReason: initTable[string, int](),
                                    cooldownStarts: initTable[string, int](),
                                    statusClasses: initTable[string, int]()),
                   sessions: initTable[string, AdminSession](),
                   staticFiles: staticFileTable())
  # The seeded credential is the starting point, not the truth: a refresh replaces
  # it in memory and, when the file is writable, on disk.
  for index, leg in cfg.legs:
    if leg.hasOauth:
      result.oauth[index].accessToken = leg.oauth.accessToken
      result.oauth[index].refreshToken = leg.oauth.refreshToken
      result.oauth[index].expiresAt = leg.oauth.expiresAt

proc legAvailable*(gateway: Gateway, index: int, now: float): bool =
  ## A cooling leg is skipped without a dial. Once the cooldown expires the leg
  ## is eligible again, and the first request that picks it is the half-open
  ## probe (§3.2): a second failure starts a fresh full cooldown. A leg the config
  ## switched off is never available, and it keeps its place in the order.
  if not gateway.cfg.legs[index].enabled:
    return false
  let runtime = gateway.legs[index]
  if runtime.coolingUntil <= 0:
    return true
  if runtime.coolingUntil > now:
    return false
  not runtime.probeInFlight

proc countEnabled[T](legs: seq[T]): int =
  for leg in legs:
    if leg.enabled:
      inc result

proc enabledLegCount*(gateway: Gateway): int =
  ## DEC-26. The number that decides whether a header rung exists to protect
  ## another leg or only to tell the caller how long to wait. Overrides are already
  ## folded into `enabled` at load.
  countEnabled(gateway.cfg.legs)

proc systemoneEnabledCount*(gateway: Gateway): int =
  countEnabled(gateway.cfg.systemone)

proc summarizeCooling[L, R](legs: seq[L], runtimes: seq[R],
                            now: float): tuple[enabled, cooling, retryAfterS: int] =
  ## Every enabled leg is cooling: how many, and how long until the first of them
  ## is eligible again. `retryAfterS` is the ceiling of that wait, so a caller is
  ## never told to retry before the gateway will dial.
  for index, leg in legs:
    if not leg.enabled:
      continue
    inc result.enabled
    let untilAt = runtimes[index].coolingUntil
    if untilAt > now:
      inc result.cooling
      let wait = int(untilAt - now) + 1
      if result.retryAfterS == 0 or wait < result.retryAfterS:
        result.retryAfterS = wait

proc coolingSummary*(gateway: Gateway,
                     now: float): tuple[enabled, cooling, retryAfterS: int] =
  summarizeCooling(gateway.cfg.legs, gateway.legs, now)

proc systemoneCoolingSummary*(gateway: Gateway,
                              now: float): tuple[enabled, cooling,
                                                 retryAfterS: int] =
  summarizeCooling(gateway.cfg.systemone, gateway.systemone, now)

proc modelDisabled*(gateway: Gateway, alias: string): bool =
  ## DEC-27. Only an explicit `false` switches an alias off; a missing key keeps
  ## the alias serving.
  gateway.cfg.overridesModels.hasKey(alias) and
    not gateway.cfg.overridesModels[alias]

proc pickWeighted[L, R](legs: seq[L], runtimes: var seq[R],
                        pool: seq[int]): int =
  ## DEC-11's smooth weighted round-robin, the nginx algorithm: every turn each
  ## candidate gains its weight, the largest current wins, and the winner pays the
  ## total back. One call per request, no durable state, and a weight of 1 on
  ## every leg degenerates to plain round-robin. The credit lives in each
  ## runtime's `weightCurrent`, indexed like `legs`.
  ## Generic since DEC-28: the chat legs and the System One legs both carry a
  ## `weight`, and the same pick decides both doors.
  var total = 0
  for index in pool:
    total += legs[index].weight
  if total <= 0:
    return pool[0]
  var chosen = pool[0]
  var best = low(int)
  for index in pool:
    runtimes[index].weightCurrent += legs[index].weight
    if runtimes[index].weightCurrent > best:
      best = runtimes[index].weightCurrent
      chosen = index
  runtimes[chosen].weightCurrent -= total
  chosen

proc pickOrder*(gateway: Gateway): seq[int] =
  ## R12a: one pick at request start, before any dial, then a walk. Balancing
  ## picks over the primaries that are available, weighted by DEC-11; the fallback
  ## only enters the pick when no primary can serve (D12.1). The walk is always the
  ## configured order: the pick, then the other primaries, then the fallbacks.
  let now = epochTime()
  var primaries: seq[int]
  var fallbacks: seq[int]
  for index in 0 ..< gateway.cfg.legs.len:
    if not gateway.legAvailable(index, now):
      continue
    if gateway.cfg.legs[index].role == lrPrimary:
      primaries.add index
    else:
      fallbacks.add index

  if not gateway.cfg.balance:
    # D12.5: strict config order, no pick to make.
    for index in 0 ..< gateway.cfg.legs.len:
      if gateway.legAvailable(index, now):
        result.add index
    if result.len > 0:
      gateway.cursor = result[0]
    return

  var pool = primaries
  if pool.len == 0:
    pool = fallbacks
  if pool.len == 0:
    return @[]

  let chosen = pickWeighted(gateway.cfg.legs, gateway.legs, pool)
  gateway.cursor = chosen

  result.add chosen
  for index in 0 ..< gateway.cfg.legs.len:
    if index != chosen and gateway.cfg.legs[index].role == lrPrimary and
       gateway.legAvailable(index, now):
      result.add index
  for index in 0 ..< gateway.cfg.legs.len:
    if index != chosen and gateway.cfg.legs[index].role == lrFallback and
       gateway.legAvailable(index, now):
      result.add index

proc cooldownSeconds*(reason: string, headerTimeouts: int,
                      headerWindowMs: int, singleLeg = false,
                      retryAfterS = -1): float =
  ## DEC-23: the class decides the width. A header timeout is the one class that
  ## widens with repetition, and its first rung is the header window that failure
  ## just cost, clamped to [HeaderTimeoutCooldownS, AvailabilityCooldownS].
  ##
  ## The window is the floor because a rung shorter than the wait it followed
  ## schedules a probe that is more expensive than the cooldown it ends: on the
  ## non-stream door the window is 90 s, so a 5 s rung would hand one caller 90 s
  ## of stall every five seconds of a real outage. A door whose window already
  ## costs a minute keeps the old flat 60 s, by construction.
  ##
  ## `headerTimeouts` is the count before this failure, so 0 is the first rung.
  ##
  ## DEC-26 adds two shapes: a rate-limited 429 cools for its Retry-After inside
  ## [5, 120] s, and a one-leg gateway caps a header rung at 15 s because there is
  ## no other leg a longer skip could protect.
  if reason in [TokenQuota429, TokenBilling402]:
    var capacity = CapacityCooldownS
    if retryAfterS > 0:
      capacity = min(max(float(retryAfterS), CapacityRetryAfterMinS),
                     CapacityCooldownS)
    return capacity
  if reason == TokenRateLimited:
    if retryAfterS > 0:
      return min(max(float(retryAfterS), RateLimitRetryAfterMinS),
                 RateLimitRetryAfterMaxS)
    return RateLimitDefaultS
  if reason != TokenHeaderTimeout:
    return AvailabilityCooldownS
  var cooldown = float(headerWindowMs) / 1000.0
  if cooldown < HeaderTimeoutCooldownS:
    cooldown = HeaderTimeoutCooldownS
  if cooldown >= AvailabilityCooldownS:
    cooldown = AvailabilityCooldownS
  else:
    for _ in 1 .. headerTimeouts:
      cooldown *= 2.0
      if cooldown >= AvailabilityCooldownS:
        cooldown = AvailabilityCooldownS
        break
  if singleLeg:
    cooldown = min(cooldown, SingleLegHeaderMaxMs.float / 1000.0)
  cooldown

proc applyCooldown[R](runtime: var R, name: string, metrics: var Metrics,
                      reason: string, headerWindowMs: int,
                      singleLeg: bool, retryAfterS: int) =
  let now = epochTime()
  let cooldown = cooldownSeconds(reason, runtime.headerTimeouts, headerWindowMs,
                                 singleLeg, retryAfterS)
  if reason == TokenHeaderTimeout:
    runtime.headerTimeouts.inc
  runtime.attempted = true
  runtime.coolingUntil = now + cooldown
  runtime.lastFailureClass = reason
  runtime.lastFailureAt = stampAt(now)
  metrics.cooldownStarts.mgetOrPut(name, 0).inc

proc startCooldown*(gateway: Gateway, index: int, reason: string,
                    headerWindowMs = HeaderDeadlineNonStreamMs,
                    singleLeg = false, retryAfterS = -1) =
  ## §3.1 and §3.2: the cooldown starts at the failure, and the leg's failure
  ## counter moves once for this request (D11.1). `headerWindowMs` is the header
  ## deadline this attempt actually waited, so the ladder's first rung can never
  ## be cheaper than the probe that would follow it (DEC-23).
  applyCooldown(gateway.legs[index], gateway.cfg.legs[index].name,
                gateway.metrics, reason, headerWindowMs, singleLeg, retryAfterS)
  gateway.legs[index].probeInFlight = false
  gateway.legs[index].failedInWindow.inc

proc markServed*(gateway: Gateway, index: int, latencyMs: int) =
  let now = epochTime()
  var runtime = addr gateway.legs[index]
  runtime.attempted = true
  runtime.coolingUntil = 0
  # DEC-23: a leg that answered is a leg that blinked, not one that is going
  # down, so the header-timeout ladder starts over at 5 s.
  runtime.headerTimeouts = 0
  runtime.lastSuccessAt = stampAt(now)
  runtime.servedInWindow.inc
  runtime.latencies.add latencyMs
  if runtime.latencies.len > LatencyRingSize:
    runtime.latencies.delete(0)

proc markAttempted*(gateway: Gateway, index: int) =
  gateway.legs[index].attempted = true

proc legStateName*(runtime: LegRuntime | SystemoneRuntime, now: float,
                   enabled = true): string =
  ## D7: `dead` is not a router state, and `unknown` is a fresh start. A leg the
  ## config switched off reads as `skipped`: still in the chain, never dialled.
  if not enabled:
    "skipped"
  elif runtime.coolingUntil > now:
    "cooling"
  elif runtime.attempted:
    "ok"
  else:
    "unknown"

proc recordEvent*(gateway: Gateway, fromRoute, toRoute, reason: string) =
  gateway.events.add FailoverEvent(at: nowStamp(), fromRoute: fromRoute,
                                   toRoute: toRoute, reason: reason)
  while gateway.events.len > FailoverEventLimit:
    gateway.events.delete(0)

# ------------------------------------------------------- systemone router ---

proc systemoneLegAvailable*(gateway: Gateway, index: int, now: float): bool =
  ## Mirrors `legAvailable`: skipped when disabled, cooling, or already running a
  ## half-open probe after cooldown expiry.
  if not gateway.cfg.systemone[index].enabled:
    return false
  let runtime = gateway.systemone[index]
  if runtime.coolingUntil <= 0:
    return true
  if runtime.coolingUntil > now:
    return false
  not runtime.probeInFlight

proc systemoneOrder*(gateway: Gateway, now: float): seq[int] =
  ## DEC-19 as amended by DEC-28. With `systemone_balance: false` (the default)
  ## this is config order and nothing else: a fallback chain, not a load balancer.
  ## With it on, the first pick is the same smooth weighted round-robin the chat
  ## door uses, over the legs that are enabled and not cooling, and the rest of the
  ## walk stays config order. A cooling leg is skipped without a dial exactly as a
  ## chat leg is.
  var pool: seq[int]
  for index in 0 ..< gateway.cfg.systemone.len:
    if gateway.systemoneLegAvailable(index, now):
      pool.add index
  if pool.len == 0:
    return @[]
  if not gateway.cfg.systemoneBalance:
    return pool
  let chosen = pickWeighted(gateway.cfg.systemone, gateway.systemone, pool)
  result.add chosen
  for index in pool:
    if index != chosen:
      result.add index

proc startSystemoneCooldown*(gateway: Gateway, index: int, reason: string,
                             headerWindowMs = HeaderDeadlineNonStreamMs,
                             singleLeg = false, retryAfterS = -1) =
  ## The same two cooldowns and the same reason tokens as the chat door, so one
  ## log is readable without knowing which door a line came from.
  applyCooldown(gateway.systemone[index], gateway.cfg.systemone[index].name,
                gateway.metrics, reason, headerWindowMs, singleLeg, retryAfterS)
  gateway.systemone[index].probeInFlight = false

proc markSystemoneServed*(gateway: Gateway, index: int) =
  let now = epochTime()
  var runtime = addr gateway.systemone[index]
  runtime.attempted = true
  runtime.coolingUntil = 0
  runtime.probeInFlight = false
  runtime.headerTimeouts = 0
  runtime.lastSuccessAt = stampAt(now)

# ------------------------------------------------------------- classification ---

proc isQuotaBody*(body: string): bool =
  ## §3.2: a quota 429 carries a quota body. The measured one is
  ## `GoUsageLimitError`; the other spellings are the "equivalents" the spec
  ## names. A plain rate limit is not this class (D9.3).
  body.contains("GoUsageLimitError") or body.contains("usage_limit") or
    body.contains("usage limit") or body.contains("insufficient_quota") or
    body.contains("QuotaExceeded")

proc modelGoneBody*(body: string): bool =
  ## A 404 whose body says the model does not exist on that leg. Matched on the
  ## provider spellings we have seen (`model_not_found`, "does not exist", "no
  ## such model") and kept narrow: a bare 404 stays a caller error, because a
  ## wrong path or a wrong host is not a dead model.
  body.contains("model_not_found") or body.contains("model not found") or
    body.contains("does not exist") or body.contains("no such model") or
    body.contains("unknown model") or body.contains("invalid model")

proc systemoneUnsupportedBody*(body: string): bool =
  ## A provider that answers "this endpoint does not take that model" is telling
  ## kori the leg is wrong for the id, not the caller. Narrow on purpose: a plain
  ## 400 from the same provider is the caller's body and must reach the caller.
  body.contains("unsupported_model") or
    body.contains("is not supported on this endpoint") or
    body.contains("does not support")

proc failureToken*(status: int, body: string, aliasMapped = false,
                   modelGone = false): string =
  ## §3.1 to §3.3. Empty string means "not a failure class": the response either
  ## served the caller or is a client error returned unchanged. `modelGone` is
  ## passed in by the caller of this proc, because only the walk knows whether the
  ## alias table named the model id this leg was sent: a caller's own id keeps the
  ## 404 it earned.
  if status == 401:
    TokenAuth401
  elif status == 400 and body.contains("MissingSessionID"):
    TokenMissingSession
  elif status == 404 and aliasMapped and modelGoneBody(body):
    TokenModelGone
  elif status == 429 and isQuotaBody(body):
    TokenQuota429
  elif status == 429:
    ## DEC-26. A 429 that is not a quota is a rate limit: it may clear in seconds,
    ## so it is its own class rather than inheriting the 900 s capacity rung.
    TokenRateLimited
  elif status == 402:
    # A provider that has run out of credit answers 402 with its own billing
    # body. It is a dead route, not a caller error: leaving it unclassified
    # handed the provider's billing text to the caller and kept a leg that
    # cannot serve in rotation (sinarcloud, 2026-11-22).
    TokenBilling402
  elif status >= 500:
    TokenUpstream5xx
  else:
    ""

proc isSuccessStatus*(status: int): bool =
  status >= 200 and status < 300

# ----------------------------------------------------------- effort & aliases ---

proc decideEffort*(leg: Leg, asked: string): EffortDecision =
  ## `asked` empty means the caller named no effort, and a leg with no `efforts`
  ## key has no ceiling: both pass through untouched. A value kori does not rank
  ## is also passed through, because there is no honest position to compare it to.
  result = EffortDecision(sent: asked)
  if not leg.hasEfforts or asked.len == 0:
    return
  let askedRank = effortRank(asked)
  if askedRank < 0:
    return
  for accepted in leg.efforts:
    if accepted == asked:
      return
  var bestRank = -1
  for accepted in leg.efforts:
    let rank = effortRank(accepted)
    if rank >= 0 and rank < askedRank and rank > bestRank:
      bestRank = rank
  if bestRank < 0:
    result.skip = true
    result.sent = ""
    return
  result.sent = EffortRanks[bestRank]
  result.clamped = true

proc effortUnsupportedBody*(asked: string): string =
  ## A client error with a body that names the value no leg could serve.
  "{\"error\":{\"type\":\"effort_unsupported\",\"message\":" &
    jsonEscape("no leg accepts reasoning_effort '" & asked & "'") & "}}"

proc effortStopWithoutDial*(dials, effortSkips: int): bool =
  ## A request the caller's own effort ended: nothing was dialled and at least
  ## one leg was skipped for its ceiling. The two skip reasons are counted
  ## separately, so a walk that also skipped an unmapped alias still reads as
  ## this case instead of being measured against the walk length.
  dials == 0 and effortSkips > 0

proc countsTowardAvailability*(availability: bool, effortStop: bool): bool =
  ## D9's window counter counts legs that could not serve. A 400 naming the
  ## caller's effort dialled nothing, so it moves no availability; a skip the
  ## walk then served past is counted exactly as before.
  availability and not effortStop

proc aliasOf*(model: string): Option[string] =
  ## `kori/<alias>` names a gateway alias; any other name is a provider id that is
  ## forwarded as it always was.
  if model.startsWith(AliasPrefix):
    some(model[AliasPrefix.len .. ^1])
  else:
    none(string)

proc unknownAliasBody*(alias: string): string =
  ## A client error with a body that says what the caller can fix.
  "{\"error\":{\"type\":\"unknown_alias\",\"message\":" &
    jsonEscape("no leg maps the model alias '" & alias & "'") & "}}"

proc aliasDisabledBody*(alias: string): string =
  ## DEC-27. Fixed shape, the caller's own alias echoed only after the same length
  ## bound an unknown alias gets.
  "{\"error\":{\"type\":\"" & TokenAliasDisabled &
    "\",\"message\":" & jsonEscape("model alias '" & alias &
    "' is switched off in the gateway") & "}}"

proc aliasTooLong*(alias: string): bool =
  ## Item 3: checked before any leg is touched, so an over-long name never reaches
  ## the walk, the log line at full length, or the response body.
  alias.len > MaxAliasBytes

proc aliasLogValue*(alias: string): string =
  ## The caller's own string, prefix included, so the line says what was asked
  ## for. A legal alias (at most MaxAliasBytes) survives whole, which is what
  ## keeps its row matching an exact `?alias=` filter; a refused one is cut to
  ## MaxAliasLogBytes on a rune boundary, so it still says which request it was
  ## without carrying the rest of a 33 MB body into the log.
  cutUtf8(AliasPrefix & alias, MaxAliasLogBytes)

proc aliasTooLongBody*(): string =
  ## Fixed text: the offending name is never echoed back.
  "{\"error\":{\"type\":\"" & TokenAliasTooLong &
    "\",\"message\":\"model alias is longer than " & $MaxAliasBytes & " bytes\"}}"

# ---------------------------------------------------------------- ring stats ---

proc ringStats*(samples: seq[int]): (Option[int], Option[int]) =
  if samples.len == 0:
    return (none(int), none(int))
  var sorted = samples
  sorted.sort()
  (some(sorted[(sorted.len - 1) div 2]), some(sorted[^1]))
