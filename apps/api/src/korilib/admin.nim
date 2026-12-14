# Admin/health/models JSON surfaces, static dashboard serving, auth gates,
# config override writes, request routing, and SIGHUP config reload.

import std/[asyncdispatch, base64, json, options, os, posix, strutils,
            sysrand, tables, times, uri]
# Status codes only: httpcore's HttpHeaders would collide with the transport's.
from std/httpcore import HttpCode, Http200, Http204, Http302, Http400, Http401,
  Http403, Http404, Http405, Http409, Http413, Http429, Http500

import qummy except Request

import ./types
import ./json_util
import ./config
import ./log_store
import ./router
import ./upstream

const
  TooManyLoginsBody* =
    "{\"error\":{\"type\":\"too_many_requests\",\"message\":\"too many failed logins\"}}"

  ## The five dashboard pages. `/login.html` is open, because a gated page that
  ## answered 401 would have no way to offer the form.
  GatedPages* = ["/", "/index.html", "/requests.html", "/routes.html", "/config.html"]

  MaxOverridesBodyBytes* = 16_384
  AuthAuditIntervalS* = 10.0
  HtmlCsp* =
    "default-src 'self'; script-src 'self'; style-src 'self'; font-src 'self'; " &
    "img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; " &
    "object-src 'none'; base-uri 'none'; form-action 'self'"

## DEC-27. Raised by the config write path and by SIGHUP, read by the main loop
## when no request is in flight.
var reloadRequested* {.volatile.}: bool = false

# ---------------------------------------------------------------- query util ---

proc parseQuery*(query: string): seq[(string, string)] =
  if query.len == 0:
    return
  for pair in query.split('&'):
    if pair.len == 0:
      continue
    let eq = pair.find('=')
    if eq < 0:
      result.add((decodeUrl(pair), ""))
    else:
      result.add((decodeUrl(pair[0 ..< eq]), decodeUrl(pair[eq + 1 .. ^1])))

proc queryValue(params: seq[(string, string)], key: string): Option[string] =
  for (name, value) in params:
    if name == key:
      return some(value)
  none(string)

proc badRequestBody(parameter: string): string =
  "{\"error\":{\"type\":\"bad_request\",\"message\":" &
    jsonEscape(parameter) & "}}"

# -------------------------------------------------------------------- state ---

proc stateJson*(gateway: Gateway): string =
  ## The seven top-level keys of CONTRACT §4, in that order. `failover_events`
  ## sits before `recent` on purpose: the harness takes the first array whose
  ## members carry a timestamp, and `recent` would match too.
  let now = epochTime()
  var root = newJObject()
  root["generated_at"] = %nowStamp()

  var gatewayNode = newJObject()
  gatewayNode["version"] = %KoriVersion
  gatewayNode["started_at"] = %gateway.startedAt
  gatewayNode["listen"] = %gateway.listenAddr
  root["gateway"] = gatewayNode

  var routes = newJArray()
  for index, leg in gateway.cfg.legs:
    let runtime = gateway.legs[index]
    var route = newJObject()
    route["name"] = %leg.name
    route["role"] = %($leg.role)
    route["model"] = %leg.model
    route["state"] = %legStateName(runtime, now, leg.enabled)
    if runtime.coolingUntil > now:
      route["cooling_until"] = %stampAt(runtime.coolingUntil)
    else:
      route["cooling_until"] = newJNull()
    if runtime.lastFailureClass.len > 0:
      route["last_failure_class"] = %runtime.lastFailureClass
    else:
      route["last_failure_class"] = newJNull()
    if runtime.lastFailureAt.len > 0:
      route["last_failure_at"] = %runtime.lastFailureAt
    else:
      route["last_failure_at"] = newJNull()
    if runtime.lastSuccessAt.len > 0:
      route["last_success_at"] = %runtime.lastSuccessAt
    else:
      route["last_success_at"] = newJNull()
    route["served_in_window"] = %runtime.servedInWindow
    route["failed_in_window"] = %runtime.failedInWindow
    let (p50, maximum) = ringStats(runtime.latencies)
    route["latency_ms_p50"] = (if p50.isSome: %p50.get else: newJNull())
    route["latency_ms_max"] = (if maximum.isSome: %maximum.get else: newJNull())
    routes.add(route)
  root["routes"] = routes

  # DEC-19. The second door's legs are reported apart from `routes`, because they
  # are not part of the chat failover chain and a dashboard that merged the two
  # would draw a walk that does not exist.
  if gateway.cfg.systemone.len > 0:
    var soLegs = newJArray()
    for index, leg in gateway.cfg.systemone:
      let runtime = gateway.systemone[index]
      var node = newJObject()
      node["name"] = %leg.name
      node["model"] = %leg.model
      node["state"] = %legStateName(runtime, now, leg.enabled)
      node["cooling_until"] = (if runtime.coolingUntil > now:
                                 %stampAt(runtime.coolingUntil) else: newJNull())
      node["last_failure_class"] = (if runtime.lastFailureClass.len > 0:
                                      %runtime.lastFailureClass else: newJNull())
      node["last_success_at"] = (if runtime.lastSuccessAt.len > 0:
                                   %runtime.lastSuccessAt else: newJNull())
      soLegs.add node
    root["systemone"] = soLegs

  var windowNode = newJObject()
  windowNode["from"] = %gateway.startedAt
  windowNode["to"] = %nowStamp()
  windowNode["requests"] = %gateway.requests
  windowNode["failover_availability"] = %gateway.failoverAvailability
  windowNode["failover_capacity"] = %gateway.failoverCapacity
  windowNode["tokens_in"] = %gateway.tokensInTotal
  windowNode["tokens_out"] = %gateway.tokensOutTotal
  # The same total /metrics prints, so a dashboard and a scraper cannot disagree.
  windowNode["cost_usd"] = %jsonFloat6(gateway.costUsdTotal)
  windowNode["cost_known_requests"] = %gateway.costUsdKnown
  root["window"] = windowNode

  var events = newJArray()
  for event in gateway.events:
    var node = newJObject()
    node["at"] = %event.at
    node["from_route"] = %event.fromRoute
    node["to_route"] = %event.toRoute
    node["reason"] = %event.reason
    events.add(node)
  root["failover_events"] = events

  # AU-05: `recent[]` is served from the in-memory ring buffer (zero disk I/O
  # per poll), seeded lazily once from the log file if present.
  ensureLogSeeded(gateway)
  var recent = newJArray()
  for row in gateway.recentLogs:
    recent.add(row)
  root["recent"] = recent
  root["limit"] = %RecentLimit
  var logFile = newJObject()
  logFile["path"] = %gateway.cfg.logPath
  logFile["exists"] = %(gateway.log.fd >= 0 or
                        (gateway.cfg.logPath.len > 0 and fileExists(gateway.cfg.logPath)))
  logFile["bytes"] = %gateway.log.bytes
  logFile["lines"] = %gateway.logLines
  root["log_file"] = logFile

  $root

proc configJson*(gateway: Gateway): string =
  ## §5.3: the loaded config, read-only, every credential redacted by the binary
  ## before serialisation. Only header names are printed, never a value.
  var root = newJObject()
  root["generated_at"] = %nowStamp()
  root["listen"] = %gateway.listenAddr
  root["version"] = %KoriVersion
  root["started_at"] = %gateway.startedAt

  var configNode = newJObject()
  configNode["path"] = %gateway.configPath
  if gateway.configModifiedAt.len > 0:
    configNode["modified_at"] = %gateway.configModifiedAt
  else:
    configNode["modified_at"] = newJNull()
  root["config"] = configNode
  root["balance"] = %gateway.cfg.balance
  root["systemone_balance"] = %gateway.cfg.systemoneBalance

  var legs = newJArray()
  for index, leg in gateway.cfg.legs:
    var node = newJObject()
    node["order"] = %(index + 1)
    node["name"] = %leg.name
    node["role"] = %($leg.role)
    node["weight"] = %leg.weight
    node["base_url"] = %redactUrl(leg.baseUrl)
    node["model"] = %leg.model
    node["enabled"] = %leg.enabledFile
    node["serving"] = %leg.enabled
    if gateway.cfg.overridesLegs.hasKey(leg.name):
      node["override"] = %gateway.cfg.overridesLegs[leg.name]
    else:
      node["override"] = newJNull()
    node["retries"] = %leg.retries
    var aliases = newJObject()
    for alias, providerId in leg.aliases:
      aliases[alias] = %providerId
    node["aliases"] = aliases
    var headers = newJArray()
    for (headerName, _) in leg.headers:
      headers.add(%headerName)
    node["headers"] = headers
    # A pool is reported by size and the index in use, never by value: how many
    # keys a leg holds and which one is live is operational, a key is a secret.
    node["keys"] = %leg.apiKeys.len
    let liveKeys = gateway.legs[index].keyCooling
    var coolingKeys = 0
    for untilAt in liveKeys:
      if untilAt > epochTime():
        inc coolingKeys
    node["keys_cooling"] = %coolingKeys
    var credential = newJObject()
    let hasLiveToken = leg.hasOauth and gateway.oauth[index].accessToken.len > 0
    credential["name"] = %(if leg.hasOauth: leg.name & " OAuth token"
                           else: leg.name & " API key")
    credential["state"] = %(if hasLiveToken or (not leg.hasOauth and
                                                leg.apiKey.len > 0): "set"
                            else: "missing")
    credential["source"] = %"file"
    var credentialRef = gateway.configPath
    if not leg.hasOauth and index < gateway.credentialRefs.len and
       gateway.credentialRefs[index].len > 0:
      credentialRef = gateway.credentialRefs[index]
    credential["ref"] = %credentialRef
    node["credential"] = credential
    # §4: the state of the refresh, never the credential. An epoch expiry is not a
    # secret; a token is.
    if leg.hasOauth:
      var oauth = newJObject()
      oauth["state"] = %(if hasLiveToken: "set" else: "missing")
      if gateway.oauth[index].expiresAt > 0:
        oauth["expires_at"] = %int64(gateway.oauth[index].expiresAt)
      else:
        oauth["expires_at"] = newJNull()
      node["oauth"] = oauth
    legs.add(node)
  root["legs"] = legs

  var timeouts = newJObject()
  timeouts["connect_ms"] = %ConnectDeadlineMs
  timeouts["tls_ms"] = %TlsDeadlineMs
  timeouts["header_ms_stream"] = %gateway.cfg.headerStreamBaseMs
  # D-2: the streaming window is a rule, not a number. The two ends and the slope
  # are published so a reader can compute what a given body gets without the source.
  timeouts["header_ms_stream_slope_per_kib"] = %gateway.cfg.headerStreamPerKiBMs
  timeouts["header_ms_stream_max"] = %gateway.cfg.headerStreamMaxMs
  timeouts["header_ms_non_stream"] = %gateway.cfg.headerNonStreamMs
  timeouts["idle_ms"] = %ChunkIdleMs
  timeouts["total_ms"] = %TotalNonStreamMs
  timeouts["total_stream_ms"] =
    %(if gateway.cfg.totalStreamMs > 0: gateway.cfg.totalStreamMs else: TotalStreamMs)
  timeouts["max_stream_bytes"] =
    %(if gateway.cfg.maxStreamBytes > 0: gateway.cfg.maxStreamBytes else: MaxStreamBytes)
  root["timeouts"] = timeouts

  if hasGuard(gateway.cfg.guard):
    var guardNode = newJObject()
    guardNode["max_usd_per_hour"] = %jsonFloat6(gateway.cfg.guard.maxUsdPerHour)
    guardNode["max_usd_per_day"] = %jsonFloat6(gateway.cfg.guard.maxUsdPerDay)
    guardNode["max_requests_per_minute"] = %gateway.cfg.guard.maxRequestsPerMinute
    root["guard"] = guardNode

  var cooldowns = newJObject()
  cooldowns["availability_s"] = %int(AvailabilityCooldownS)
  cooldowns["quota_s"] = %int(CapacityCooldownS)
  # DEC-23: the header-timeout ladder starts here and doubles per consecutive
  # timeout, so a reader can compute the second rung without the source.
  cooldowns["header_timeout_s"] = %int(HeaderTimeoutCooldownS)
  cooldowns["header_timeout_max_s"] = %int(AvailabilityCooldownS)
  # DEC-26: a one-leg gateway caps the header rung here, because there is no other
  # leg a longer skip could protect.
  cooldowns["single_leg_header_max_s"] = %int(SingleLegHeaderMaxMs div 1000)
  root["cooldowns"] = cooldowns

  var logNode = newJObject()
  logNode["path"] = %gateway.cfg.logPath
  logNode["append_only"] = %true
  logNode["redacted"] = %true
  # `append_only` stays true under rotation: every write is still one append to
  # the file it targets. Rotation renames a finished file, it never rewrites one.
  logNode["rotate_bytes"] = %int64(gateway.cfg.logRotateBytes)
  logNode["keep"] = %gateway.cfg.logKeep
  root["log"] = logNode

  var prices = newJObject()
  for model, price in gateway.cfg.prices:
    var entry = newJObject()
    entry["in"] = %jsonFloat6(price.usdIn)
    entry["out"] = %jsonFloat6(price.usdOut)
    prices[model] = entry
  root["prices"] = prices

  var reload = newJObject()
  reload["count"] = %gateway.reloads
  reload["at"] = (if gateway.lastReloadAt.len > 0: %gateway.lastReloadAt
                  else: newJNull())
  reload["error"] = (if gateway.lastReloadError.len > 0: %gateway.lastReloadError
                     else: newJNull())
  root["reload"] = reload

  # DEC-27. The switch block exactly as the binary holds it, so the dashboard can
  # say what is overridden without reading the file. Values only; no credential.
  var overridesNode = newJObject()
  var legOverrides = newJObject()
  for name, value in gateway.cfg.overridesLegs:
    legOverrides[name] = %value
  var modelOverrides = newJObject()
  for name, value in gateway.cfg.overridesModels:
    modelOverrides[name] = %value
  overridesNode["legs"] = legOverrides
  overridesNode["models"] = modelOverrides
  if gateway.cfg.overridesUpdatedAt.len > 0:
    overridesNode["updated_at"] = %gateway.cfg.overridesUpdatedAt
  else:
    overridesNode["updated_at"] = newJNull()
  root["overrides"] = overridesNode

  var writes = newJObject()
  writes["count"] = %gateway.adminWrites
  writes["last_at"] = (if gateway.lastAdminWriteAt.len > 0:
                         %gateway.lastAdminWriteAt else: newJNull())
  writes["last_action"] = (if gateway.lastAdminWriteAction.len > 0:
                             %gateway.lastAdminWriteAction else: newJNull())
  root["admin_writes"] = writes

  # DEC-19. Reported beside the chat legs, never inside them: a System One leg is
  # not part of that walk, and a dashboard that merged the two lists would draw a
  # failover chain that does not exist. The credential is reported the same way,
  # as state and a file reference, never a value.
  if gateway.cfg.systemone.len > 0:
    var soLegs = newJArray()
    for index, leg in gateway.cfg.systemone:
      var node = newJObject()
      node["order"] = %(index + 1)
      node["name"] = %leg.name
      node["base_url"] = %redactUrl(leg.baseUrl)
      node["model"] = %leg.model
      node["weight"] = %leg.weight
      node["enabled"] = %leg.enabled
      var headers = newJArray()
      for (headerName, _) in leg.headers:
        headers.add(%headerName)
      node["headers"] = headers
      var credential = newJObject()
      credential["name"] = %(leg.name & " API key")
      credential["state"] = %(if leg.apiKey.len > 0: "set" else: "missing")
      credential["source"] = %"file"
      credential["ref"] = %gateway.configPath
      node["credential"] = credential
      soLegs.add(node)
    root["systemone"] = soLegs

  $root

proc healthzJson*(): string =
  "{\"status\":\"ok\",\"version\":" & jsonEscape(KoriVersion) &
    ",\"revision\":" & jsonEscape(KoriRevision) & "}"

proc deepHealthJson*(gateway: Gateway): string =
  ## P1: `/healthz?deep` reports the state kori already keeps, per leg. Zero dials
  ## and zero tokens: an active probe would spend the owner's quota to answer a
  ## question the router already knows. Liveness stays `status: ok` here as well,
  ## because the process answering at all is the liveness fact.
  let now = epochTime()
  var root = newJObject()
  root["status"] = %"ok"
  root["version"] = %KoriVersion
  root["revision"] = %KoriRevision
  var legs = newJArray()
  for index, leg in gateway.cfg.legs:
    let runtime = gateway.legs[index]
    var node = newJObject()
    node["name"] = %leg.name
    node["role"] = %($leg.role)
    node["state"] = %legStateName(runtime, now, leg.enabled)
    node["cooling_until"] = (if runtime.coolingUntil > now: %stampAt(runtime.coolingUntil)
                             else: newJNull())
    node["last_success_at"] = (if runtime.lastSuccessAt.len > 0: %runtime.lastSuccessAt
                               else: newJNull())
    node["last_failure_at"] = (if runtime.lastFailureAt.len > 0: %runtime.lastFailureAt
                               else: newJNull())
    node["last_failure_class"] = (if runtime.lastFailureClass.len > 0:
                                    %runtime.lastFailureClass else: newJNull())
    node["served_in_window"] = %runtime.servedInWindow
    node["failed_in_window"] = %runtime.failedInWindow
    legs.add(node)
  root["legs"] = legs
  $root

proc modelsJson*(gateway: Gateway): string =
  ## P0 item 1: the model list an OpenAI client probes before it will talk to a
  ## gateway. Derived from the config, never from a provider: one entry per
  ## `kori/<alias>` and one per leg id that the config names or the leg is sent.
  var data = newJArray()
  var seen = initTable[string, bool]()
  var aliasNames: seq[string]

  # Aliases first, in leg order, and deduplicated: the same name on two legs is one
  # model to the caller, and the alias table resolves it per leg.
  for leg in gateway.cfg.legs:
    for alias in leg.aliases.keys:
      let name = AliasPrefix & alias
      if seen.hasKey(name):
        continue
      seen[name] = true
      aliasNames.add name
  for name in aliasNames:
    var node = newJObject()
    node["id"] = %name
    node["object"] = %"model"
    node["owned_by"] = %"kori"
    data.add node

  # Then the concrete ids. A leg's `model` is what that leg is sent; a leg without
  # one is sent the caller's string, so it contributes no id of its own.
  for leg in gateway.cfg.legs:
    if not leg.hasModel:
      continue
    if seen.hasKey(leg.model):
      continue
    seen[leg.model] = true
    var node = newJObject()
    node["id"] = %leg.model
    node["object"] = %"model"
    node["owned_by"] = %leg.name
    data.add node

  var root = newJObject()
  root["object"] = %"list"
  root["data"] = data
  $root

# ------------------------------------------------------------------ handlers ---

proc addSecurityHeaders*(headers: var HttpHeaders, isHtml = false) =
  headers["X-Content-Type-Options"] = "nosniff"
  headers["X-Frame-Options"] = "DENY"
  headers["Referrer-Policy"] = "no-referrer"
  headers["Permissions-Policy"] = "camera=(), microphone=(), geolocation=()"
  headers["Cross-Origin-Opener-Policy"] = "same-origin"
  if isHtml:
    headers["Content-Security-Policy"] = HtmlCsp

proc respondJson(request: Request, status: HttpCode,
                 body: string): Future[void] {.async.} =
  ## Every JSON answer goes through here, so the headers a JSON read surface
  ## needs are set once: `no-store` keeps a proxy or a browser from caching a
  ## gated read, and security headers protect against sniffing/framing.
  var headers = newHttpHeaders()
  headers["Content-Type"] = "application/json"
  headers["Cache-Control"] = "no-store"
  addSecurityHeaders(headers, isHtml = false)
  # Declared here, not by `respond`: it would otherwise measure the empty HEAD
  # payload and answer `Content-Length: 0`, which is not the length a GET answers.
  headers["Content-Length"] = $body.len
  await request.respond(int(status), headers, body)

proc respondTooManyRequests(request: Request, body: string,
                            retryAfterS = 60): Future[void] {.async.} =
  var headers = newHttpHeaders()
  headers["Content-Type"] = "application/json"
  headers["Cache-Control"] = "no-store"
  headers["Retry-After"] = $retryAfterS
  addSecurityHeaders(headers, isHtml = false)
  headers["Content-Length"] = $body.len
  await request.respond(int(Http429), headers, body)

proc respondMethodNotAllowed(request: Request, allow = "GET"): Future[void] {.async.} =
  ## D11 point 4: the refusal names the methods the surface answers. A HEAD gets
  ## no body (RFC 9110 §9.3.2), which is why every refusal is built here rather
  ## than in five copies that each forgot it.
  var headers = newHttpHeaders()
  headers["Content-Type"] = "application/json"
  headers["Cache-Control"] = "no-store"
  addSecurityHeaders(headers, isHtml = false)
  headers["Allow"] = allow
  let full = "{\"error\":{\"type\":\"method_not_allowed\",\"message\":" & $ %allow & "}}"
  headers["Content-Length"] = $full.len
  await request.respond(int(Http405), headers, full)

proc handleAdminLog(gateway: Gateway,
                    request: Request): Future[void] {.async.} =
  ## §5.2. A malformed value is a 400 with the parameter's name and no file read.
  let params = parseQuery(request.query)
  var offset = 0
  var limit = 50
  var filter = LogFilter(stream: -1)

  let limitValue = queryValue(params, "limit")
  if limitValue.isSome:
    var parsed = -1
    try:
      parsed = parseInt(limitValue.get)
    except CatchableError:
      parsed = -1
    if parsed < 1 or parsed > 200:
      await respondJson(request, Http400, badRequestBody("limit"))
      return
    limit = parsed

  let offsetValue = queryValue(params, "offset")
  if offsetValue.isSome:
    var parsed = -1
    try:
      parsed = parseInt(offsetValue.get)
    except CatchableError:
      parsed = -1
    if parsed < 0:
      await respondJson(request, Http400, badRequestBody("offset"))
      return
    offset = parsed

  let routeValue = queryValue(params, "route")
  if routeValue.isSome:
    filter.hasRoute = true
    filter.route = routeValue.get

  let aliasValue = queryValue(params, "alias")
  if aliasValue.isSome:
    filter.hasAlias = true
    filter.alias = aliasValue.get

  let classValue = queryValue(params, "status_class")
  if classValue.isSome:
    case classValue.get
    of "2xx": filter.statusClass = 2
    of "4xx": filter.statusClass = 4
    of "5xx": filter.statusClass = 5
    else:
      await respondJson(request, Http400, badRequestBody("status_class"))
      return

  let reasonValue = queryValue(params, "reason")
  if reasonValue.isSome:
    filter.hasReason = true
    filter.reason = if reasonValue.get == "none": "" else: reasonValue.get

  let streamValue = queryValue(params, "stream")
  if streamValue.isSome:
    case streamValue.get
    of "true": filter.stream = 1
    of "false": filter.stream = 0
    else:
      await respondJson(request, Http400, badRequestBody("stream"))
      return

  let sinceValue = queryValue(params, "since")
  if sinceValue.isSome:
    let moment = parseRfc3339(sinceValue.get)
    if moment.isNone:
      await respondJson(request, Http400, badRequestBody("since"))
      return
    filter.hasSince = true
    filter.sinceEpoch = moment.get

  let page = readLogTail(gateway.cfg.logPath, gateway.logLines, offset, limit,
                         filter)

  var root = newJObject()
  root["generated_at"] = %nowStamp()
  root["source"] = %(if page.reachedBeginning: "whole" else: "tail")
  var fileNode = newJObject()
  fileNode["path"] = %gateway.cfg.logPath
  fileNode["bytes"] = %page.bytes
  fileNode["lines"] = %page.lines
  fileNode["exists"] = %page.exists
  root["file"] = fileNode
  root["offset"] = %offset
  root["limit"] = %limit
  var rows = newJArray()
  for row in page.rows:
    rows.add(row)
  root["rows"] = rows
  var scan = newJObject()
  scan["lines_scanned"] = %page.linesScanned
  scan["budget"] = %LogScanBudget
  scan["budget_exhausted"] = %page.budgetExhausted
  if page.oldestReadAt.len > 0:
    scan["oldest_read_at"] = %page.oldestReadAt
  else:
    scan["oldest_read_at"] = newJNull()
  root["scan"] = scan
  root["more_older"] = %page.moreOlder

  await respondJson(request, Http200, $root)

proc cacheControlFor*(path: string): string =
  if path.startsWith("/assets/"):
    StaticAssetCache
  elif path.startsWith("/fonts/"):
    StaticFontCache
  else:
    StaticNoStore

proc resolveStaticPath*(requestPath: string): string =
  ## "/" is the only alias, and it is a fixed one. Every other path is handed to
  ## the table unchanged: no prefix rule and no index fallback, so a missing file
  ## stays missing instead of quietly serving index.html with a 200.
  if requestPath.len == 0 or requestPath == "/": "/index.html"
  else: requestPath

proc notFoundBody(): string =
  "{\"error\":{\"type\":\"not_found\",\"message\":\"no such path\"}}"

# --------------------------------------------------------- SHA-256 (FIPS 180-4) ---

const Sha256K: array[64, uint32] = [
  0x428a2f98'u32, 0x71374491'u32, 0xb5c0fbcf'u32, 0xe9b5dba5'u32,
  0x3956c25b'u32, 0x59f111f1'u32, 0x923f82a4'u32, 0xab1c5ed5'u32,
  0xd807aa98'u32, 0x12835b01'u32, 0x243185be'u32, 0x550c7dc3'u32,
  0x72be5d74'u32, 0x80deb1fe'u32, 0x9bdc06a7'u32, 0xc19bf174'u32,
  0xe49b69c1'u32, 0xefbe4786'u32, 0x0fc19dc6'u32, 0x240ca1cc'u32,
  0x2de92c6f'u32, 0x4a7484aa'u32, 0x5cb0a9dc'u32, 0x76f988da'u32,
  0x983e5152'u32, 0xa831c66d'u32, 0xb00327c8'u32, 0xbf597fc7'u32,
  0xc6e00bf3'u32, 0xd5a79147'u32, 0x06ca6351'u32, 0x14292967'u32,
  0x27b70a85'u32, 0x2e1b2138'u32, 0x4d2c6dfc'u32, 0x53380d13'u32,
  0x650a7354'u32, 0x766a0abb'u32, 0x81c2c92e'u32, 0x92722c85'u32,
  0xa2bfe8a1'u32, 0xa81a664b'u32, 0xc24b8b70'u32, 0xc76c51a3'u32,
  0xd192e819'u32, 0xd6990624'u32, 0xf40e3585'u32, 0x106aa070'u32,
  0x19a4c116'u32, 0x1e376c08'u32, 0x2748774c'u32, 0x34b0bcb5'u32,
  0x391c0cb3'u32, 0x4ed8aa4a'u32, 0x5b9cca4f'u32, 0x682e6ff3'u32,
  0x748f82ee'u32, 0x78a5636f'u32, 0x84c87814'u32, 0x8cc70208'u32,
  0x90befffa'u32, 0xa4506ceb'u32, 0xbef9a3f7'u32, 0xc67178f2'u32
]

template rotr32(x, n: uint32): uint32 =
  (x shr n) or (x shl (32'u32 - n))

proc sha256Bytes*(data: string): array[32, byte] =
  var h: array[8, uint32] = [
    0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
    0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32
  ]
  let bitLen = uint64(data.len) * 8'u64
  let rem = (data.len + 1) mod 64
  let padZeros = if rem <= 56: 56 - rem else: 120 - rem
  let totalLen = data.len + 1 + padZeros + 8
  var buf = newSeq[byte](totalLen)
  for i in 0 ..< data.len:
    buf[i] = byte(data[i])
  buf[data.len] = 0x80'u8
  for i in 0 ..< 8:
    buf[totalLen - 8 + i] = byte((bitLen shr uint64((7 - i) * 8)) and 0xff'u64)

  var w: array[64, uint32]
  var offset = 0
  while offset < totalLen:
    for i in 0 ..< 16:
      let j = offset + i * 4
      w[i] = (uint32(buf[j]) shl 24) or (uint32(buf[j + 1]) shl 16) or
             (uint32(buf[j + 2]) shl 8) or uint32(buf[j + 3])
    for i in 16 ..< 64:
      let s0 = rotr32(w[i - 15], 7'u32) xor rotr32(w[i - 15], 18'u32) xor
               (w[i - 15] shr 3'u32)
      let s1 = rotr32(w[i - 2], 17'u32) xor rotr32(w[i - 2], 19'u32) xor
               (w[i - 2] shr 10'u32)
      w[i] = w[i - 16] + s0 + w[i - 7] + s1
    var a = h[0]; var b = h[1]; var c = h[2]; var d = h[3]
    var e = h[4]; var f = h[5]; var g = h[6]; var hh = h[7]
    for i in 0 ..< 64:
      let S1 = rotr32(e, 6'u32) xor rotr32(e, 11'u32) xor rotr32(e, 25'u32)
      let ch = (e and f) xor ((not e) and g)
      let temp1 = hh + S1 + ch + Sha256K[i] + w[i]
      let S0 = rotr32(a, 2'u32) xor rotr32(a, 13'u32) xor rotr32(a, 22'u32)
      let maj = (a and b) xor (a and c) xor (b and c)
      let temp2 = S0 + maj
      hh = g; g = f; f = e; e = d + temp1
      d = c; c = b; b = a; a = temp1 + temp2
    h[0] += a; h[1] += b; h[2] += c; h[3] += d
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh
    offset += 64

  for i in 0 ..< 8:
    result[i * 4]     = byte((h[i] shr 24) and 0xff'u32)
    result[i * 4 + 1] = byte((h[i] shr 16) and 0xff'u32)
    result[i * 4 + 2] = byte((h[i] shr 8) and 0xff'u32)
    result[i * 4 + 3] = byte(h[i] and 0xff'u32)

proc sha256Hex*(data: string): string =
  const hexDigits = "0123456789abcdef"
  let digest = sha256Bytes(data)
  result = newString(64)
  for i in 0 ..< 32:
    result[i * 2] = hexDigits[int(digest[i] shr 4)]
    result[i * 2 + 1] = hexDigits[int(digest[i] and 0x0f'u8)]

# -------------------------------------------------------------- admin gate ---
#
# DEC-20 / AU-02 / AU-04 / AU-05. Stat-cached token file reader, fixed-32-byte
# SHA-256 constant-time comparison, per-IP rate limiting + bounded tarpit, and
# immediate session revocation on token rotation.

type
  TokenCacheEntry = object
    mtimeSec: int64
    mtimeNsec: int64
    size: int64
    ino: uint64
    dev: uint64
    value: Option[string]

var tokenFileCache = initTable[string, TokenCacheEntry]()

proc readTokenFile(path: string): Option[string] =
  var st: Stat
  if posix.stat(path.cstring, st) != 0 or not S_ISREG(st.st_mode):
    tokenFileCache.del(path)
    return none(string)
  let mSec = int64(st.st_mtim.tv_sec)
  let mNsec = int64(st.st_mtim.tv_nsec)
  let fSize = int64(st.st_size)
  let fIno = uint64(st.st_ino)
  let fDev = uint64(st.st_dev)
  if tokenFileCache.hasKey(path):
    let cached = tokenFileCache[path]
    if cached.mtimeSec == mSec and cached.mtimeNsec == mNsec and
       cached.size == fSize and cached.ino == fIno and cached.dev == fDev:
      return cached.value
  var raw: string
  try:
    raw = readFile(path)
  except CatchableError:
    tokenFileCache.del(path)
    return none(string)
  let token = raw.strip()
  let val = if token.len == 0: none(string) else: some(token)
  if tokenFileCache.len >= 32:
    tokenFileCache.clear()
  tokenFileCache[path] = TokenCacheEntry(
    mtimeSec: mSec, mtimeNsec: mNsec, size: fSize,
    ino: fIno, dev: fDev, value: val)
  val

proc adminTokenPath*(): string =
  ## Resolved per request so the environment is the only place the path is set:
  ## never a config key (it would show up in /admin/config) and never an argument
  ## (it would show up in `ps`).
  let fromEnv = getEnv(AdminTokenEnv)
  if fromEnv.len > 0: fromEnv else: DefaultAdminTokenFile

proc readAdminToken*(): Option[string] =
  ## Stat-cached per request, so replacing the file rotates the token without a
  ## restart and without open/read syscalls on cache hits.
  readTokenFile(adminTokenPath())

proc readAdminWriteToken*(): Option[string] =
  ## DEC-27. The same file contract as the read token, in its own path. A host
  ## without this file has no write surface at all: the caller gets the 404 the
  ## read gate answers without a token.
  let fromEnv = getEnv(AdminWriteTokenEnv)
  let path = if fromEnv.len > 0: fromEnv else: DefaultAdminWriteTokenFile
  readTokenFile(path)

proc constantTimeEquals*(actual, supplied: string): bool =
  ## Fixed 32-byte SHA-256 comparison with a volatile accumulator: never leaks
  ## the secret's length via timing and never short-circuits on mismatch.
  let ha = sha256Bytes(actual)
  let hb = sha256Bytes(supplied)
  var diff {.volatile.}: byte = 0
  for i in 0 ..< 32:
    diff = diff or (ha[i] xor hb[i])
  diff == 0

proc sanitizeIpKey(raw: string): string =
  var s = raw.strip()
  if s.len > 64:
    s.setLen(64)
  result = newStringOfCap(s.len)
  for ch in s:
    if ord(ch) >= 0x20 and ord(ch) < 0x7f:
      result.add ch
  result = result.strip()
  if result.len == 0:
    result = "direct"

proc trustProxyEffective(cfg: Config): bool =
  if cfg.hasTrustProxyHeaders: cfg.trustProxyHeaders
  else: cfg.listenHost in ["127.0.0.1", "::1"]

proc clientIp*(gateway: Gateway, request: Request): string =
  ## Real client IP key for per-IP rate limiting. Trusts CF-Connecting-IP /
  ## X-Forwarded-For only when behind a trusted local proxy (or explicitly opted in).
  if trustProxyEffective(gateway.cfg):
    for v in headerValues(request.headers, "CF-Connecting-IP"):
      let trimmed = v.strip()
      if trimmed.len > 0:
        return sanitizeIpKey(trimmed)
    for v in headerValues(request.headers, "X-Forwarded-For"):
      let comma = v.find(',')
      let first = (if comma >= 0: v[0 ..< comma] else: v).strip()
      if first.len > 0:
        return sanitizeIpKey(first)
  if request.remoteIp.len > 0:
    return sanitizeIpKey(request.remoteIp)
  "direct"

proc logSecurityAlert*(gateway: Gateway, kind, detail: string) =
  ## Rate-limited stderr audit line (<= 1 per AuthAuditIntervalS), summarizing
  ## suppressed events. Never receives or logs credentials or cookies.
  let now = epochTime()
  if gateway.authAuditLastLog > 0 and now - gateway.authAuditLastLog < AuthAuditIntervalS:
    inc gateway.authAuditSuppressed
    return
  let suppressed = gateway.authAuditSuppressed
  gateway.authAuditSuppressed = 0
  gateway.authAuditLastLog = now
  var line = "kori: " & kind & " " & detail
  if suppressed > 0:
    line.add " (suppressed=" & $suppressed & ")"
  stderr.writeLine(line)

proc bearerValue*(request: Request): string =
  ## The `Bearer` scheme only, case-insensitive, and the whole remaining value is
  ## the credential: a token with a space in it stays intact.
  let values = headerValues(request.headers, "Authorization")
  for value in values:
    let trimmed = value.strip()
    if trimmed.len > 7 and trimmed[0 ..< 7].toLowerAscii() == "bearer ":
      return trimmed[7 .. ^1].strip()

proc sessionCookieValue*(request: Request): string =
  ## The first `kori_admin` the request carries. A malformed pair is skipped, not
  ## rejected: the gate only ever needs one usable credential.
  let values = headerValues(request.headers, "Cookie")
  for value in values:
    for part in value.split(';'):
      let pair = part.strip()
      let eq = pair.find('=')
      if eq > 0 and pair[0 ..< eq].strip() == AdminCookieName:
        return pair[eq + 1 .. ^1].strip()

proc adminDeniedBody*(): string =
  ## Fixed, with no parameter: nothing the caller sent can reach it.
  "{\"error\":{\"type\":\"unauthorized\",\"message\":\"admin token required\"}}"

proc apiDeniedBody*(): string =
  ## Fixed, with no parameter: nothing the caller sent can reach it.
  "{\"error\":{\"type\":\"unauthorized\",\"message\":\"api token required\"}}"

proc apiGate*(request: Request): bool =
  ## Read per request so rotating the file needs no restart. When
  ## KORI_API_TOKEN_FILE is unset or empty /v1/* stays open; when set it fails
  ## closed on missing, unreadable or empty files and demands a matching bearer.
  let path = getEnv(ApiTokenEnv)
  if path.len == 0:
    return true
  let token = readTokenFile(path)
  if token.isNone:
    return false
  let bearer = bearerValue(request)
  bearer.len > 0 and constantTimeEquals(token.get, bearer)

proc acceptsHtml*(request: Request): bool =
  ## Explicit only. `curl` sends `*/*` by default, and a wildcard is not a request
  ## for a page: a script gets the 401 that says why, a browser gets the form.
  let values = headerValues(request.headers, "Accept")
  for value in values:
    for part in value.split(','):
      let media = part.split(';')[0].strip().toLowerAscii()
      if media == "text/html" or media == "application/xhtml+xml":
        return true
  false

proc isGatedPage*(path: string): bool =
  path in GatedPages

proc pruneSessions*(gateway: Gateway, now: float) =
  var expired: seq[string]
  for id, session in gateway.sessions:
    if session.expiresAt <= now:
      expired.add id
  for id in expired:
    gateway.sessions.del id

proc pruneLoginFailures*(gateway: Gateway, now: float) =
  var kept: seq[float]
  for at in gateway.loginFailures:
    if now - at < AdminLoginWindowS:
      kept.add at
  gateway.loginFailures = kept
  var emptyIps: seq[string]
  for ip, times in gateway.loginFailuresByIp:
    var ipKept: seq[float]
    for at in times:
      if now - at < AdminLoginWindowS:
        ipKept.add at
    if ipKept.len == 0:
      emptyIps.add ip
    else:
      gateway.loginFailuresByIp[ip] = ipKept
  for ip in emptyIps:
    gateway.loginFailuresByIp.del(ip)

proc pruneIpBucket(gateway: Gateway, ip: string, now: float): int =
  if not gateway.loginFailuresByIp.hasKey(ip):
    return 0
  var kept: seq[float]
  for at in gateway.loginFailuresByIp[ip]:
    if now - at < AdminLoginWindowS:
      kept.add at
  if kept.len == 0:
    gateway.loginFailuresByIp.del(ip)
    return 0
  gateway.loginFailuresByIp[ip] = kept
  kept.len

proc isIpAuthBlocked*(gateway: Gateway, ip: string, now: float): bool =
  pruneIpBucket(gateway, ip, now) >= MaxAdminLoginFailures

proc recordAuthFailure*(gateway: Gateway, ip: string, now: float): int =
  discard pruneIpBucket(gateway, ip, now)
  if not gateway.loginFailuresByIp.hasKey(ip) and
     gateway.loginFailuresByIp.len >= MaxTrackedIps:
    pruneLoginFailures(gateway, now)
    if gateway.loginFailuresByIp.len >= MaxTrackedIps:
      var oldestIp = ""
      var oldestAt = 0.0
      for existing, times in gateway.loginFailuresByIp:
        let latest = if times.len > 0: times[^1] else: 0.0
        if oldestIp.len == 0 or latest < oldestAt:
          oldestIp = existing
          oldestAt = latest
      if oldestIp.len > 0:
        gateway.loginFailuresByIp.del(oldestIp)
  if gateway.loginFailuresByIp.hasKey(ip):
    if gateway.loginFailuresByIp[ip].len < MaxAdminLoginFailures:
      gateway.loginFailuresByIp[ip].add now
    result = gateway.loginFailuresByIp[ip].len
  else:
    gateway.loginFailuresByIp[ip] = @[now]
    result = 1

proc authTarpit*(gateway: Gateway, failures: int): Future[void] {.async.} =
  ## Progressive delay capped at 1000 ms and bounded to MaxTarpitInFlight slots
  ## so a flood of bad logins never starves the worker pool.
  let delayMs = min(1000, 100 * max(failures, 1))
  if delayMs <= 0 or gateway.tarpitInFlight >= MaxTarpitInFlight:
    return
  inc gateway.tarpitInFlight
  try:
    await sleepAsync(delayMs)
  finally:
    dec gateway.tarpitInFlight

proc headerIs*(request: Request, name, want: string): bool =
  ## Exact, case-insensitive header *name* (the table already is), exact value.
  ## Used for the one non-simple header a cookie write must carry (DEC-27).
  for value in headerValues(request.headers, name):
    if value.strip() == want:
      return true
  false

proc sessionMatchesToken(session: AdminSession,
                         readToken, writeToken: Option[string]): bool =
  if session.tokenHash.len == 0:
    return false
  case session.scope
  of asRead:
    readToken.isSome and
      constantTimeEquals(sha256Hex(readToken.get), session.tokenHash)
  of asWrite:
    writeToken.isSome and
      constantTimeEquals(sha256Hex(writeToken.get), session.tokenHash)

proc adminWriteGate*(gateway: Gateway, request: Request): AdminWriteGate =
  ## DEC-27 / AU-02 / AU-04. Constant-time SHA-256 compare, immediate deletion
  ## of sessions minted by a rotated token, per-IP block before compare, and
  ## CSRF header check on cookie writes.
  let token = readAdminWriteToken()
  if token.isNone:
    return awNoToken
  let readToken = readAdminToken()
  let now = epochTime()
  pruneSessions(gateway, now)
  let cookie = sessionCookieValue(request)
  if cookie.len > 0 and gateway.sessions.hasKey(cookie):
    let session = gateway.sessions[cookie]
    if session.expiresAt > now and sessionMatchesToken(session, readToken, token):
      if session.scope == asWrite:
        if headerIs(request, "X-Kori-Write", "1"):
          return awOk
        return awCsrf
    else:
      gateway.sessions.del(cookie)
  let bearer = bearerValue(request)
  if bearer.len > 0:
    let ip = clientIp(gateway, request)
    if isIpAuthBlocked(gateway, ip, now):
      return awDenied
    let writeOk = constantTimeEquals(token.get, bearer)
    let readOk = readToken.isSome and constantTimeEquals(readToken.get, bearer)
    if writeOk:
      return awOk
    if readOk:
      return awForbidden
  if cookie.len > 0 and gateway.sessions.hasKey(cookie):
    let session = gateway.sessions[cookie]
    if session.expiresAt > now and sessionMatchesToken(session, readToken, token):
      return awForbidden
  awDenied

proc adminGate*(gateway: Gateway, request: Request): AdminGate =
  ## Supports read-only, dual-token, and write-only deployments. Verifies
  ## session.tokenHash against the active token for session.scope and evicts
  ## immediately on mismatch; evaluates both read and write bearers without
  ## short-circuiting.
  let readToken = readAdminToken()
  let writeToken = readAdminWriteToken()
  if readToken.isNone and writeToken.isNone:
    return agNoToken
  let now = epochTime()
  pruneSessions(gateway, now)
  let cookie = sessionCookieValue(request)
  if cookie.len > 0 and gateway.sessions.hasKey(cookie):
    let session = gateway.sessions[cookie]
    if session.expiresAt > now and sessionMatchesToken(session, readToken, writeToken):
      return agOk
    gateway.sessions.del(cookie)
  let bearer = bearerValue(request)
  if bearer.len > 0:
    let ip = clientIp(gateway, request)
    if isIpAuthBlocked(gateway, ip, now):
      return agDenied
    let readOk = readToken.isSome and constantTimeEquals(readToken.get, bearer)
    let writeOk = writeToken.isSome and constantTimeEquals(writeToken.get, bearer)
    if readOk or writeOk:
      return agOk
  agDenied

proc startSession*(gateway: Gateway, scope = asRead,
                   tokenHash = ""): Option[string] =
  ## A session id that is guessable is not a gate, so no CSPRNG means no session
  ## and the caller is told the surface is unavailable rather than let in.
  ## AU-04: stores the SHA-256 hex digest of the token that minted the session
  ## for both read and write scopes so token rotation revokes immediately.
  var bytes: array[AdminSessionBytes, byte]
  if not urandom(bytes):
    return none(string)
  var id = encode(bytes, safe = true)
  # Unpadded: `=` is legal in a cookie value but needs quoting, and 32 bytes
  # encode to 43 characters without it.
  while id.len > 0 and id[^1] == '=':
    id.setLen(id.len - 1)
  let now = epochTime()
  pruneSessions(gateway, now)
  if gateway.sessions.len >= MaxAdminSessions:
    # The cap is a bound on memory, not a queue: the entry closest to expiring
    # goes, which is the one a caller is least likely to still be using.
    var oldestId = ""
    var oldestAt = 0.0
    for existing, session in gateway.sessions:
      if oldestId.len == 0 or session.expiresAt < oldestAt:
        oldestId = existing
        oldestAt = session.expiresAt
    gateway.sessions.del oldestId
  let ttl = if scope == asWrite: AdminWriteSessionTtlS else: AdminSessionTtlS
  gateway.sessions[id] = AdminSession(expiresAt: now + ttl, scope: scope,
                                      tokenHash: tokenHash)
  some(id)

proc sessionCookie*(value: string, maxAge: int): string =
  AdminCookieName & "=" & value &
    "; HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age=" & $maxAge

proc respondGateDenied*(request: Request, page: bool): Future[void] {.async.} =
  ## A page the browser asked for redirects to the form; everything else gets the
  ## 401 that names the problem. `no-store` keeps a browser from caching either.
  var headers = newHttpHeaders()
  headers["Cache-Control"] = "no-store"
  addSecurityHeaders(headers, isHtml = false)
  if page and acceptsHtml(request):
    headers["Location"] = "/login.html"
    await request.respond(int(Http302), headers, "")
    return
  headers["Content-Type"] = "application/json"
  let full = adminDeniedBody()
  headers["Content-Length"] = $full.len
  await request.respond(int(Http401), headers, full)

proc respondGateMissing*(request: Request): Future[void] {.async.} =
  ## Contract 2: a gateway with no token proves nothing about having one, so the
  ## gated surface does not exist to a caller who cannot be authenticated. Never
  ## 401 and never 500: the answer is the same 404 an unknown path gets.
  await respondJson(request, Http404, notFoundBody())

proc gateAdminRead(gateway: Gateway, request: Request,
                   page: bool): Future[bool] {.async.} =
  let readToken = readAdminToken()
  let writeToken = readAdminWriteToken()
  if readToken.isNone and writeToken.isNone:
    await respondGateMissing(request)
    return false
  let now = epochTime()
  let ip = clientIp(gateway, request)
  let bearer = bearerValue(request)
  if bearer.len > 0 and isIpAuthBlocked(gateway, ip, now):
    gateway.logSecurityAlert("auth", "rate_limited ip=" & ip & " path=" & request.path)
    await respondTooManyRequests(request, TooManyLoginsBody)
    return false
  case gateway.adminGate(request)
  of agNoToken:
    await respondGateMissing(request)
    return false
  of agDenied:
    if bearer.len > 0:
      let count = recordAuthFailure(gateway, ip, now)
      gateway.logSecurityAlert("auth", "bearer_denied ip=" & ip & " path=" & request.path)
      await authTarpit(gateway, count)
    await respondGateDenied(request, page = page)
    return false
  of agOk:
    return true

proc gateApi(gateway: Gateway, request: Request): Future[bool] {.async.} =
  let path = getEnv(ApiTokenEnv)
  if path.len == 0:
    return true
  let now = epochTime()
  let ip = clientIp(gateway, request)
  let bearer = bearerValue(request)
  if bearer.len > 0 and isIpAuthBlocked(gateway, ip, now):
    gateway.logSecurityAlert("auth", "api_rate_limited ip=" & ip & " path=" & request.path)
    await respondTooManyRequests(request, TooManyLoginsBody)
    return false
  let token = readTokenFile(path)
  if token.isSome and bearer.len > 0 and constantTimeEquals(token.get, bearer):
    return true
  if bearer.len > 0:
    let count = recordAuthFailure(gateway, ip, now)
    gateway.logSecurityAlert("auth", "api_bearer_denied ip=" & ip & " path=" & request.path)
    await authTarpit(gateway, count)
  await respondJson(request, Http401, apiDeniedBody())
  false

# ------------------------------------------------------------- spend guard ---

proc budgetExceededBody*(message: string): string =
  "{\"error\":{\"type\":\"" & TokenBudgetExceeded & "\",\"message\":" &
    jsonEscape(message) & "}}"

proc checkGuard*(gateway: Gateway): Option[string] =
  ## AU-06: opt-in spend & RPM circuit breaker over in-memory rolling samples.
  let g = gateway.cfg.guard
  if not hasGuard(g):
    return none(string)
  ensureLogSeeded(gateway)
  let now = epochTime()
  pruneGuardSamples(gateway, now)
  var hourUsd = 0.0
  var dayUsd = 0.0
  var minuteReqs = 0
  for sample in gateway.guardSamples:
    let age = now - sample.at
    if age <= GuardWindowS:
      dayUsd += sample.costUsd
    if age <= 3600.0:
      hourUsd += sample.costUsd
    if age <= 60.0:
      inc minuteReqs
  if g.maxRequestsPerMinute > 0 and minuteReqs >= g.maxRequestsPerMinute:
    return some("rate limit exceeded: " & $minuteReqs & "/" &
                $g.maxRequestsPerMinute & " requests in the last minute")
  if g.maxUsdPerHour > 0 and hourUsd >= g.maxUsdPerHour:
    return some("hourly spend cap reached ($" & formatFloat(hourUsd, ffDecimal, 4) &
                " / $" & formatFloat(g.maxUsdPerHour, ffDecimal, 4) & ")")
  if g.maxUsdPerDay > 0 and dayUsd >= g.maxUsdPerDay:
    return some("daily spend cap reached ($" & formatFloat(dayUsd, ffDecimal, 4) &
                " / $" & formatFloat(g.maxUsdPerDay, ffDecimal, 4) & ")")
  none(string)

# ------------------------------------------------------------ config write ---
# DEC-27. The only mutation the admin surface accepts: two switch maps, patched
# into the config file by text, validated by the same loader the process boots
# with, and applied in memory without moving the leg list.

proc writeScopeBody*(): string =
  "{\"error\":{\"type\":\"write_scope_required\",\"message\":\"a write token is required for this endpoint\"}}"

proc csrfHeaderBody*(): string =
  "{\"error\":{\"type\":\"csrf_header_required\",\"message\":\"X-Kori-Write: 1 is required for a cookie write\"}}"

proc lastLegBody*(): string =
  "{\"error\":{\"type\":\"last_leg\",\"message\":\"this would switch off the last serving provider; send confirm_last_leg to do it anyway\"}}"

proc adminBadBody*(message: string): string =
  "{\"error\":{\"type\":\"bad_request\",\"message\":" & jsonEscape(message) & "}}"

proc handleAdminOverrides(gateway: Gateway,
                          request: Request): Future[void] {.async.} =
  let writeToken = readAdminWriteToken()
  if writeToken.isNone:
    await respondGateMissing(request)
    return
  let now = epochTime()
  let ip = clientIp(gateway, request)
  let bearer = bearerValue(request)
  if bearer.len > 0 and isIpAuthBlocked(gateway, ip, now):
    gateway.logSecurityAlert("auth", "rate_limited ip=" & ip & " path=" & request.path)
    await respondTooManyRequests(request, TooManyLoginsBody)
    return
  case gateway.adminWriteGate(request)
  of awNoToken: await respondGateMissing(request); return
  of awDenied:
    if bearer.len > 0:
      let count = recordAuthFailure(gateway, ip, now)
      gateway.logSecurityAlert("auth", "bearer_denied ip=" & ip & " path=" & request.path)
      await authTarpit(gateway, count)
    await respondGateDenied(request, page = false)
    return
  of awForbidden:
    gateway.logSecurityAlert("auth", "write_forbidden ip=" & ip & " path=" & request.path)
    await respondJson(request, Http403, writeScopeBody())
    return
  of awCsrf:
    gateway.logSecurityAlert("auth", "csrf_denied ip=" & ip & " path=" & request.path)
    await respondJson(request, Http403, csrfHeaderBody())
    return
  of awOk: discard

  if request.body.len > MaxOverridesBodyBytes:
    await respondJson(request, Http413,
      "{\"error\":{\"type\":\"body_too_large\",\"message\":\"overrides body is larger than 16 KiB\"}}")
    return
  var node: JsonNode
  try:
    node = parseJson(request.body)
  except CatchableError:
    await respondJson(request, Http400, adminBadBody("body is not valid JSON"))
    return
  if node.kind != JObject:
    await respondJson(request, Http400, adminBadBody("body must be a JSON object"))
    return

  var confirmLast = false
  var legs = initTable[string, bool]()
  var models = initTable[string, bool]()
  for key, value in node:
    case key
    of "confirm_last_leg":
      if value.kind != JBool:
        await respondJson(request, Http400,
          adminBadBody("confirm_last_leg must be true or false"))
        return
      confirmLast = value.getBool()
    of "legs":
      if value.kind != JObject:
        await respondJson(request, Http400, adminBadBody("legs must be an object"))
        return
      for name, flag in value:
        if flag.kind != JBool:
          await respondJson(request, Http400,
            adminBadBody("legs." & name & " must be true or false"))
          return
        legs[name] = flag.getBool()
    of "models":
      if value.kind != JObject:
        await respondJson(request, Http400, adminBadBody("models must be an object"))
        return
      for name, flag in value:
        if flag.kind != JBool:
          await respondJson(request, Http400,
            adminBadBody("models." & name & " must be true or false"))
          return
        models[name] = flag.getBool()
    else:
      await respondJson(request, Http400,
        adminBadBody("overrides." & key & " is not a known key"))
      return

  # Only names the config knows. A typo is refused here rather than written into a
  # file the next reload would refuse whole.
  for name in legs.keys:
    var known = false
    for leg in gateway.cfg.legs:
      if leg.name == name:
        known = true
        break
    if not known:
      await respondJson(request, Http400,
        adminBadBody("legs." & name & " names no leg"))
      return
  for name in models.keys:
    var known = false
    for leg in gateway.cfg.legs:
      if leg.aliases.hasKey(name):
        known = true
        break
    if not known:
      await respondJson(request, Http400,
        adminBadBody("models." & name & " names no model alias"))
      return

  # The last-leg guard: the file's own `enabled` is the baseline, not the value an
  # earlier override wrote.
  var serving = 0
  for leg in gateway.cfg.legs:
    let effective =
      if legs.hasKey(leg.name): legs[leg.name] else: leg.enabledFile
    if effective:
      inc serving
  if serving == 0 and not confirmLast:
    await respondJson(request, Http409, lastLegBody())
    return

  if gateway.configPath.len == 0:
    await respondJson(request, Http500,
      adminBadBody("this process has no config path to write"))
    return
  var raw: string
  try:
    raw = readFile(gateway.configPath)
  except CatchableError:
    await respondJson(request, Http500,
      adminBadBody("cannot read the config file back"))
    return
  let originalSize = raw.len
  var originalMtime = fromUnix(0)
  try:
    originalMtime = getLastModificationTime(gateway.configPath)
  except CatchableError:
    discard

  let stamp = nowStamp()
  var legPairs: seq[(string, bool)]
  for name, flag in legs:
    legPairs.add (name, flag)
  var modelPairs: seq[(string, bool)]
  for name, flag in models:
    modelPairs.add (name, flag)
  let valueText = "{\"legs\":" & overrideMapText(legPairs) &
    ",\"models\":" & overrideMapText(modelPairs) &
    ",\"updated_at\":" & jsonEscape(stamp) & "}"
  let patched = patchOverridesText(raw, valueText)
  if patched.len == 0:
    await respondJson(request, Http500,
      adminBadBody("the config file has no closing object to patch"))
    return
  try:
    discard loadConfigText(patched, gateway.configPath)
  except ConfigError:
    await respondJson(request, Http500,
      adminBadBody("the patched config did not validate; nothing was written"))
    return
  # An external hand edit or an OAuth refresh between the read and the write is a
  # conflict, not a file to clobber.
  var currentMtime = fromUnix(0)
  try:
    currentMtime = getLastModificationTime(gateway.configPath)
  except CatchableError:
    discard
  var sizeChanged = true
  try:
    sizeChanged = getFileSize(gateway.configPath) != originalSize.int64
  except CatchableError:
    discard
  if currentMtime != originalMtime or sizeChanged:
    await respondJson(request, Http409,
      "{\"error\":{\"type\":\"config_changed\",\"message\":\"the config changed while the write was prepared; retry\"}}")
    return

  # One generation of backup beside the original, same 0600 mode, then the same
  # temp-and-rename the OAuth write-back already uses.
  if not writeFileAtomic(gateway.configPath & ".bak", raw):
    await respondJson(request, Http500,
      adminBadBody("cannot write the config backup"))
    return
  if not writeFileAtomic(gateway.configPath, patched):
    await respondJson(request, Http500,
      adminBadBody("cannot write the config file"))
    return

  # Apply now without touching the leg list: `enabled` is a field future requests
  # read, and nothing holds an index across this block. The reload is requested as
  # well, so the in-memory config and the file converge at the next quiet moment.
  gateway.cfg.overridesLegs = legs
  gateway.cfg.overridesModels = models
  gateway.cfg.overridesUpdatedAt = stamp
  for index in 0 ..< gateway.cfg.legs.len:
    let name = gateway.cfg.legs[index].name
    gateway.cfg.legs[index].enabled =
      if legs.hasKey(name): legs[name] else: gateway.cfg.legs[index].enabledFile
  inc gateway.adminWrites
  gateway.lastAdminWriteAt = stamp
  gateway.lastAdminWriteAction = "overrides"
  reloadRequested = true
  stderr.writeLine("kori: admin overrides written, " & $legs.len &
                   " leg(s), " & $models.len & " model(s)")

  var root = newJObject()
  root["written"] = %true
  root["applied"] = %true
  root["reload_requested"] = %true
  root["updated_at"] = %stamp
  var legNode = newJObject()
  for name, flag in legs:
    legNode[name] = %flag
  var modelNode = newJObject()
  for name, flag in models:
    modelNode[name] = %flag
  var overrides = newJObject()
  overrides["legs"] = legNode
  overrides["models"] = modelNode
  root["overrides"] = overrides
  await respondJson(request, Http200, $root)

proc handleSessionLogin(gateway: Gateway,
                        request: Request): Future[void] {.async.} =
  ## AU-02 / AU-04: per-IP rate limit checked BEFORE comparing credentials,
  ## non-short-circuit dual compare, SHA-256 session token hash, and bounded tarpit.
  if request.httpMethod != "POST":
    await respondMethodNotAllowed(request, allow = "POST")
    return
  let token = readAdminToken()
  let writeToken = readAdminWriteToken()
  if token.isNone and writeToken.isNone:
    await respondGateMissing(request)
    return
  let now = epochTime()
  let ip = clientIp(gateway, request)
  if isIpAuthBlocked(gateway, ip, now):
    gateway.logSecurityAlert("auth", "login_rate_limited ip=" & ip & " path=/session/login")
    await respondTooManyRequests(request, TooManyLoginsBody)
    return
  var supplied = ""
  if request.body.len <= MaxLoginBodyBytes:
    try:
      let node = parseJson(request.body)
      if node.kind == JObject and node.hasKey("token") and
         node["token"].kind == JString:
        supplied = node["token"].getStr()
    except CatchableError:
      # A body that is not this shape is a failed login, not a 400.
      discard
  # Evaluate both comparisons unconditionally so timing cannot distinguish scopes.
  let writeMatch = writeToken.isSome and constantTimeEquals(writeToken.get, supplied)
  let readMatch = token.isSome and constantTimeEquals(token.get, supplied)
  var scope = asRead
  var matchedToken = ""
  if supplied.len > 0 and writeMatch:
    scope = asWrite
    matchedToken = writeToken.get
  elif supplied.len > 0 and readMatch:
    scope = asRead
    matchedToken = token.get
  if matchedToken.len > 0:
    let sessionId = startSession(gateway, scope, sha256Hex(matchedToken))
    if sessionId.isNone:
      await respondJson(request, Http500,
        "{\"error\":{\"type\":\"session_unavailable\",\"message\":\"no session could be created\"}}")
      return
    var headers = newHttpHeaders()
    let ttl = if scope == asWrite: AdminWriteSessionTtlS else: AdminSessionTtlS
    headers["Set-Cookie"] = sessionCookie(sessionId.get, int(ttl))
    headers["Cache-Control"] = "no-store"
    addSecurityHeaders(headers, isHtml = false)
    await request.respond(int(Http204), headers, "")
    return
  let count = recordAuthFailure(gateway, ip, now)
  gateway.logSecurityAlert("auth", "login_failed ip=" & ip & " path=/session/login")
  await authTarpit(gateway, count)
  await respondJson(request, Http401, adminDeniedBody())

proc handleSessionLogout(gateway: Gateway,
                         request: Request): Future[void] {.async.} =
  ## Idempotent on purpose: an unknown or absent cookie still drops nothing and
  ## still clears the browser's copy, so a stale tab logs out in one click.
  if request.httpMethod != "POST":
    await respondMethodNotAllowed(request, allow = "POST")
    return
  let id = sessionCookieValue(request)
  if id.len > 0 and gateway.sessions.hasKey(id):
    gateway.sessions.del id
  var headers = newHttpHeaders()
  headers["Set-Cookie"] = sessionCookie("", 0)
  headers["Cache-Control"] = "no-store"
  addSecurityHeaders(headers, isHtml = false)
  await request.respond(int(Http204), headers, "")

proc handleSessionLogoutAll(gateway: Gateway,
                            request: Request): Future[void] {.async.} =
  ## AU-04: requires an authenticated admin credential, revokes every session
  ## in memory, and clears the caller's cookie.
  if request.httpMethod != "POST":
    await respondMethodNotAllowed(request, allow = "POST")
    return
  if not await gateway.gateAdminRead(request, page = false):
    return
  gateway.sessions.clear()
  var headers = newHttpHeaders()
  headers["Set-Cookie"] = sessionCookie("", 0)
  headers["Cache-Control"] = "no-store"
  addSecurityHeaders(headers, isHtml = false)
  await request.respond(int(Http204), headers, "")

proc handleStatic(gateway: Gateway,
                  request: Request): Future[void] {.async.} =
  ## The four pages, /assets/* and /fonts/*, from the compiled table only.
  if request.httpMethod notin ["GET", "HEAD"]:
    await respondMethodNotAllowed(request, allow = "GET, HEAD")
    return

  let path = resolveStaticPath(request.path)
  if not gateway.staticFiles.hasKey(path):
    await respondJson(request, Http404, notFoundBody())
    return

  # DEC-20 §3. The five pages carry the numbers, so they sit behind the gate.
  # `/login.html` and `/assets/*`, `/fonts/*` stay open.
  if isGatedPage(path):
    if not await gateway.gateAdminRead(request, page = true):
      return

  let entry = gateway.staticFiles[path]
  var headers: HttpHeaders
  headers["Content-Type"] = entry.contentType
  headers["Content-Length"] = $entry.body.len
  headers["Cache-Control"] = cacheControlFor(path)
  addSecurityHeaders(headers, isHtml = path.endsWith(".html"))
  # A HEAD gets the same headers and no body; the length is the body's.
  await request.respond(200, headers, entry.body)

# ------------------------------------------------------------------ routing ---

proc rawTargetPath*(uri: string): Option[string] =
  ## Origin-form path parsed straight from the raw request-target so a URL
  ## parser cannot decode `%2f` or strip a `//host` authority ahead of routing.
  if uri.len == 0 or uri[0] != '/':
    return none(string)
  let stopAt = uri.find({'?', '#'})
  let path = if stopAt >= 0: uri[0 ..< stopAt] else: uri
  if path.contains("//") or path.contains("/..") or
     path.contains('%') or path.contains('\\'):
    return none(string)
  for ch in path:
    if ord(ch) < 0x20 or ord(ch) == 0x7f:
      return none(string)
  some(path)

proc routeRequest(gateway: Gateway, request: sink Request): Future[void] {.async.} =
  ## `sink` so the two proxy doors can take the caller's body away with a move
  ## instead of a copy. Everything else on this surface reads the request and
  ## answers with a small body of its own, so a plain `Request` is what those
  ## doors keep.
  let path = request.path
  if path.find({'?', '#'}) >= 0 or rawTargetPath(path).isNone:
    await respondJson(request, Http400, badRequestBody("invalid request path"))
    return
  if path == "/healthz":
    if request.httpMethod notin ["GET", "HEAD"]:
      await respondMethodNotAllowed(request, allow = "GET, HEAD")
    else:
      let deep = queryValue(parseQuery(request.query), "deep")
      if deep.isSome and deep.get.toLowerAscii() notin ["0", "false", "no"]:
        if await gateway.gateAdminRead(request, page = false):
          await respondJson(request, Http200, gateway.deepHealthJson())
      else:
        await respondJson(request, Http200, healthzJson())
  elif path == "/v1/models":
    if not await gateway.gateApi(request):
      return
    if request.httpMethod notin ["GET", "HEAD"]:
      await respondMethodNotAllowed(request, allow = "GET, HEAD")
    else:
      await respondJson(request, Http200, gateway.modelsJson())
  elif path == "/session/login":
    await gateway.handleSessionLogin(request)
  elif path == "/session/logout":
    await gateway.handleSessionLogout(request)
  elif path == "/session/logout-all":
    await gateway.handleSessionLogoutAll(request)
  elif path == "/metrics":
    if request.httpMethod notin ["GET", "HEAD"]:
      await respondMethodNotAllowed(request, allow = "GET, HEAD")
    else:
      if await gateway.gateAdminRead(request, page = false):
        let body = gateway.metricsText()
        var headers: HttpHeaders
        headers["Content-Type"] = "text/plain; version=0.0.4; charset=utf-8"
        headers["Cache-Control"] = "no-store"
        addSecurityHeaders(headers, isHtml = false)
        headers["Content-Length"] = $body.len
        await request.respond(200, headers, body)
  elif path == "/admin/overrides":
    if request.httpMethod != "PUT":
      await respondMethodNotAllowed(request, allow = "PUT")
    else:
      await gateway.handleAdminOverrides(request)
  elif path.startsWith("/admin/"):
    if request.httpMethod notin ["GET", "HEAD"]:
      await respondMethodNotAllowed(request)
    else:
      if await gateway.gateAdminRead(request, page = false):
        if path == "/admin/state":
          await respondJson(request, Http200, gateway.stateJson())
        elif path == "/admin/log":
          await gateway.handleAdminLog(request)
        elif path == "/admin/config":
          await respondJson(request, Http200, gateway.configJson())
        else:
          await respondJson(request, Http404, notFoundBody())
  elif path == "/v1/chat/completions":
    if not await gateway.gateApi(request):
      return
    if request.httpMethod != "POST":
      await respondMethodNotAllowed(request, allow = "POST")
    else:
      let guardTrip = checkGuard(gateway)
      if guardTrip.isSome:
        inc gateway.metrics.budgetExceededTotal
        gateway.logSecurityAlert("guard", "budget_exceeded path=/v1/chat/completions")
        await respondTooManyRequests(request, budgetExceededBody(guardTrip.get))
      else:
        await gateway.handleChat(asCaller(request))
  elif path == "/v1/systemone":
    if not await gateway.gateApi(request):
      return
    if gateway.cfg.systemone.len == 0:
      await respondJson(request, Http404, notFoundBody())
    elif request.httpMethod != "POST":
      await respondMethodNotAllowed(request, allow = "POST")
    else:
      let guardTrip = checkGuard(gateway)
      if guardTrip.isSome:
        inc gateway.metrics.budgetExceededTotal
        gateway.logSecurityAlert("guard", "budget_exceeded path=/v1/systemone")
        await respondTooManyRequests(request, budgetExceededBody(guardTrip.get))
      else:
        await gateway.handleSystemone(asCaller(request))
  else:
    # Last in the chain on purpose: /healthz, /admin/* and /v1/* keep their
    # priority, so the D11 envelope is untouched by the static surface.
    await gateway.handleStatic(request)

proc dispatch*(gateway: Gateway, request: sink Request): Future[void] {.async.} =
  ## Every client request passes here, so a shutdown knows how much is still in
  ## flight without asking the transport. `inFlight` is touched only on the
  ## dispatcher thread: the drain, SIGHUP's "wait for zero" and the admin surfaces
  ## all run there, so no lock is needed.
  inc gateway.inFlight
  try:
    # DEC-24 is the transport's now: qummy opens every accepted socket with
    # TCP_NODELAY already set, so a response never waits on Nagle.
    await gateway.routeRequest(request)
  finally:
    dec gateway.inFlight

# ------------------------------------------------------------------- reload ---

proc reloadConfig*(gateway: Gateway): bool =
  ## Read the same config path again and apply it in place. A config that does not
  ## parse, does not validate, or that moves the listener is refused whole: the
  ## process keeps serving the config it already proved. Rotation state, cooldowns
  ## and live OAuth tokens survive by leg name where the leg still exists.
  let path = gateway.configPath
  if path.len == 0:
    return false
  var fresh: Config
  try:
    fresh = loadConfig(path)
    applyCli(fresh, gateway.cli)
  except ConfigError as error:
    gateway.lastReloadError = error.msg
    stderr.writeLine("kori: SIGHUP reload refused, still serving the old config: " &
                     error.msg)
    return false
  # A listener cannot move under a running server, and pretending otherwise would
  # leave /admin/config reporting an address nothing is bound to.
  if fresh.listenHost != gateway.cfg.listenHost or
     fresh.listenPort != gateway.cfg.listenPort:
    gateway.lastReloadError = "listen address or port changed; restart to move the listener"
    stderr.writeLine("kori: SIGHUP reload refused, still serving the old config: " &
                     gateway.lastReloadError)
    return false
  if fresh.logPath != gateway.cfg.logPath:
    var reopened: RequestLog
    try:
      reopened = openRequestLog(fresh.logPath, fresh.logRotateBytes, fresh.logKeep)
    except ConfigError as error:
      gateway.lastReloadError = error.msg
      stderr.writeLine("kori: SIGHUP reload refused, still serving the old config: " &
                       error.msg)
      return false
    discard posix.close(gateway.log.fd)
    gateway.log = reopened
    gateway.logLines = log_store.countLines(fresh.logPath)
    gateway.logSeeded = false
    gateway.recentLogs.setLen(0)
    gateway.guardSamples.setLen(0)
  else:
    # Same file: keep the fd and its byte counter, take the new policy.
    gateway.log.rotateBytes = fresh.logRotateBytes
    gateway.log.keep = fresh.logKeep

  let hadGuard = hasGuard(gateway.cfg.guard)
  # Router state follows a leg by name. A leg that disappeared loses its state,
  # which is correct: nothing will dial it again. A leg that was added starts
  # fresh, which is the same state a restart would have given it.
  var oldLegs = gateway.cfg.legs
  var oldRuntime = gateway.legs
  var oldOauth = gateway.oauth
  var oldSystemone = gateway.cfg.systemone
  var oldSoRuntime = gateway.systemone
  var runtime = newSeq[LegRuntime](fresh.legs.len)
  var oauth = newSeq[OauthState](fresh.legs.len)
  for index, leg in fresh.legs:
    for oldIndex, oldLeg in oldLegs:
      if oldLeg.name != leg.name:
        continue
      runtime[index] = oldRuntime[oldIndex]
      # AU-07: rotated or resized key pools must not inherit stale cooldowns.
      if oldLeg.apiKeys != leg.apiKeys:
        runtime[index].keyIndex = 0
        runtime[index].keyCooling.setLen(0)
      # The config may have rotated the seed token on disk; a token this process
      # refreshed is newer than the file only when the file still carries the old
      # one, so the in-memory value wins when it is not expired.
      let freshSeed = leg.oauth.accessToken
      let lived = oldOauth[oldIndex]
      if leg.hasOauth and lived.accessToken.len > 0 and
         lived.accessToken != freshSeed and
         (lived.expiresAt <= 0 or lived.expiresAt > epochTime()):
        oauth[index] = lived
      elif leg.hasOauth:
        oauth[index].accessToken = leg.oauth.accessToken
        oauth[index].refreshToken = leg.oauth.refreshToken
        oauth[index].expiresAt = leg.oauth.expiresAt
      break
  gateway.cfg = fresh
  gateway.legs = runtime
  gateway.oauth = oauth
  if hasGuard(fresh.guard) and not hadGuard and gateway.guardSamples.len == 0:
    seedGuardSamples(gateway)
  # DEC-19: a System One leg's state follows its name across a reload for the
  # same reason a chat leg's does.
  var freshSoRuntime = newSeq[SystemoneRuntime](fresh.systemone.len)
  for index, leg in fresh.systemone:
    for oldIndex, oldLeg in oldSystemone:
      if oldLeg.name != leg.name:
        continue
      freshSoRuntime[index] = oldSoRuntime[oldIndex]
      break
  gateway.systemone = freshSoRuntime
  gateway.credentialRefs = credentialRefs(path, fresh.legs.len)
  try:
    gateway.configModifiedAt = rfc3339(getLastModificationTime(path).local)
  except CatchableError:
    discard
  inc gateway.reloads
  gateway.lastReloadAt = nowStamp()
  gateway.lastReloadError = ""
  stderr.writeLine("kori: SIGHUP reload applied, " & $fresh.legs.len &
                   " leg(s), reload #" & $gateway.reloads)
  true
