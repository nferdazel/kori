# Caller response helpers, upstream socket I/O, OAuth credential refresh,
# key-pool rotation, retry policy, and chat / System One proxy handlers.

import std/[asyncdispatch, asyncnet, json, net, options, os, strutils,
            tables, times, uri]

import qummy except Request

import ./types
import ./json_util
import ./config
import ./log_store
import ./router

# ----------------------------------------------------------- caller response ---

proc headerValues*(headers: HttpHeaders, name: string): seq[string] =
  ## Every value for one header name. A name can repeat, so a credential may be in any
  ## of them.
  for (key, value) in headers:
    if cmpIgnoreCase(key, name) == 0:
      result.add value

proc newHttpHeaders*(): HttpHeaders = default(HttpHeaders)

proc newHttpHeaders*(pairs: openArray[(string, string)]): HttpHeaders =
  for (name, value) in pairs:
    result[name] = value

proc respond*(request: Request | Caller, status: int,
              headers: HttpHeaders, body: string): Future[void] {.async.} =
  ## The one place a response leaves kori: the transport writes the status line, the
  ## `Date` and the HEAD body strip. Callers pin `Content-Length`, which keeps HEAD
  ## reporting the GET length and stops the transport from re-compressing. Async only
  ## because every caller already awaits.
  if request.wire != nil:
    request.wire.respond(status, headers, body)
  elif request.onRespond != nil:
    request.onRespond(status, headers, body)

proc sendFull*(request: Request | Caller, code: int, contentType: string,
               body: string): Future[void] {.async.} =
  ## Serves both the plain `Request` of the small doors and the `Caller` of the chat
  ## path; Nim does not deref a ref to match a `Request` parameter.
  var headers: HttpHeaders
  headers["Content-Type"] = contentType
  headers["Content-Length"] = $body.len
  await request.respond(code, headers, body)

proc sendErrorBody(request: Request | Caller, code: int,
                   payload: string): Future[void] {.async.} =
  await request.sendFull(code, "application/json", payload)

proc sendErrorBodyWithHeaders(request: Request | Caller, code: int, payload: string,
                              extra: seq[(string, string)]): Future[void] {.async.} =
  var headers: HttpHeaders
  headers["Content-Type"] = "application/json"
  headers["Content-Length"] = $payload.len
  headers["Cache-Control"] = "no-store"
  for pair in extra:
    headers[pair[0]] = pair[1]
  await request.respond(code, headers, payload)

proc sseErrorEvent(reason: string, message: string): string =
  "event: error\ndata: {\"error\":{\"type\":" & jsonEscape(reason) &
    ",\"message\":" & jsonEscape(message) & "}}\n\n"

proc allLegsFailedBody(message: string): string =
  "{\"error\":{\"type\":\"all_legs_failed\",\"message\":" &
    jsonEscape(message) & "}}"

proc allLegsCoolingBody(retryAfterS: int): string =
  ## DEC-26. The gateway never dialled: the code is 503, the body names the state
  ## and the wait, and no leg name reaches the caller.
  "{\"error\":{\"type\":\"all_legs_cooling\",\"message\":" &
    jsonEscape("no leg can serve this request now; retry in " & $retryAfterS &
               "s") &
    ",\"retry_after_s\":" & $retryAfterS & "}}"

proc noLegEnabledBody(): string =
  "{\"error\":{\"type\":\"no_leg_enabled\",\"message\":" &
    jsonEscape("every provider is switched off in the gateway") & "}}"

proc credentialRefreshBody(reason, detail: string): string =
  ## §4: the type is the reason token, so a caller can tell a credential problem
  ## from a provider problem without reading prose.
  "{\"error\":{\"type\":" & jsonEscape(reason) & ",\"message\":" &
    jsonEscape(detail) & "}}"

# --------------------------------------------------------------- upstream io ---

proc remainingMs(deadline: float): int =
  let left = int((deadline - epochTime()) * 1000.0)
  if left < 0: 0 else: left

proc deadlineIn(ms: int): float =
  epochTime() + ms.float / 1000.0

proc streamHeaderDeadlineMs*(baseMs, perKiBMs, maxMs, bodyBytes: int): int =
  ## SPEC §3b.1 with the size slope of D-2, with the numbers passed in so the
  ## config owns them (DEC-26). A body of zero bytes still gets the floor.
  if bodyBytes <= 0 or perKiBMs <= 0:
    return baseMs
  min(baseMs + (bodyBytes div 1024) * perKiBMs, maxMs)

proc streamHeaderDeadlineMs*(bodyBytes: int): int =
  ## The compiled defaults, kept for callers that have no config in hand and for
  ## the unit tests that pin the shipped numbers.
  streamHeaderDeadlineMs(HeaderDeadlineStreamMs, HeaderDeadlineStreamPerKiBMs,
                         HeaderDeadlineStreamMaxMs, bodyBytes)

proc awaitRecv(socket: AsyncSocket, maxBytes: int,
               deadline: float): Future[RecvOut] {.async.} =
  let budget = remainingMs(deadline)
  if budget <= 0:
    return RecvOut(kind: rkTimeout)
  let pending = socket.recv(maxBytes)
  if not await withTimeout(pending, budget):
    return RecvOut(kind: rkTimeout)
  if pending.failed:
    return RecvOut(kind: rkError)
  let data = pending.read()
  if data.len == 0:
    RecvOut(kind: rkEof)
  else:
    RecvOut(kind: rkData, data: data)

proc awaitSend(socket: AsyncSocket, data: string,
               deadline: float): Future[bool] {.async.} =
  let budget = remainingMs(deadline)
  if budget <= 0:
    return false
  let pending = socket.send(data)
  if not await withTimeout(pending, budget):
    return false
  not pending.failed

proc truncateIfEof(got: RecvOut): RecvOut =
  ## A body that stops before its framing says it is done did not end, it died.
  if got.kind == rkEof: RecvOut(kind: rkTruncated) else: got

proc readLine(reader: UpstreamReader, deadline: float): Future[RecvOut] {.async.} =
  while true:
    let stop = reader.buf.find("\r\n")
    if stop >= 0:
      result = RecvOut(kind: rkData, data: reader.buf[0 ..< stop])
      reader.buf = reader.buf[stop + 2 .. ^1]
      return
    let got = await awaitRecv(reader.socket, 8192, deadline)
    if got.kind != rkData:
      return got
    reader.buf.add got.data

proc readSlice(reader: UpstreamReader,
               deadline: float): Future[RecvOut] {.async.} =
  ## The next slice of decoded body, chunked decoding included. `rkData` with a
  ## non-empty string, `rkEof` at the end, `rkTimeout`/`rkError` otherwise.
  if reader.finished:
    return RecvOut(kind: rkEof)
  case reader.mode
  of bmEof:
    if reader.buf.len > 0:
      result = RecvOut(kind: rkData, data: reader.buf)
      reader.buf = ""
      return
    result = await awaitRecv(reader.socket, 16_384, deadline)
    if result.kind == rkEof:
      reader.finished = true
  of bmLength:
    if reader.remaining <= 0:
      reader.finished = true
      return RecvOut(kind: rkEof)
    if reader.buf.len > 0:
      let take = min(reader.buf.len, reader.remaining)
      result = RecvOut(kind: rkData, data: reader.buf[0 ..< take])
      reader.buf = reader.buf[take .. ^1]
      reader.remaining -= take
      return
    let want = min(16_384, reader.remaining)
    result = await awaitRecv(reader.socket, want, deadline)
    if result.kind == rkData:
      reader.remaining -= result.data.len
    elif result.kind == rkEof:
      # Content-Length promised more than the connection delivered (§5.3).
      reader.finished = true
      result = RecvOut(kind: rkTruncated)
  of bmChunked:
    while true:
      if reader.chunkRemaining == 0:
        if reader.needCrlf:
          let crlf = await reader.readLine(deadline)
          if crlf.kind != rkData:
            return truncateIfEof(crlf)
          reader.needCrlf = false
        let sizeLine = await reader.readLine(deadline)
        if sizeLine.kind != rkData:
          return truncateIfEof(sizeLine)
        let rawSize = sizeLine.data.split(';')[0].strip()
        var size = 0
        try:
          size = parseHexInt(rawSize)
        except ValueError:
          reader.finished = true
          return RecvOut(kind: rkError)
        if size == 0:
          # Trailer section: read until the blank line.
          while true:
            let trailer = await reader.readLine(deadline)
            if trailer.kind != rkData or trailer.data.len == 0:
              break
          reader.finished = true
          return RecvOut(kind: rkEof)
        reader.chunkRemaining = size
      if reader.buf.len > 0:
        let take = min(reader.buf.len, reader.chunkRemaining)
        result = RecvOut(kind: rkData, data: reader.buf[0 ..< take])
        reader.buf = reader.buf[take .. ^1]
        reader.chunkRemaining -= take
        if reader.chunkRemaining == 0:
          reader.needCrlf = true
        return
      let want = min(16_384, reader.chunkRemaining)
      result = await awaitRecv(reader.socket, want, deadline)
      if result.kind != rkData:
        return truncateIfEof(result)
      reader.chunkRemaining -= result.data.len
      if reader.chunkRemaining == 0:
        reader.needCrlf = true
      return

proc parseHead(raw: string): tuple[status: int, headers: seq[(string, string)]] =
  let lines = raw.split("\r\n")
  if lines.len == 0:
    return (0, @[])
  let statusParts = lines[0].split(' ')
  if statusParts.len < 2:
    return (0, @[])
  try:
    result.status = parseInt(statusParts[1])
  except ValueError:
    return (0, @[])
  for index in 1 ..< lines.len:
    let line = lines[index]
    if line.len == 0:
      continue
    let colon = line.find(':')
    if colon <= 0:
      continue
    result.headers.add((line[0 ..< colon].strip().toLowerAscii(),
                        line[colon + 1 .. ^1].strip()))

proc headerValue(headers: seq[(string, string)], name: string): string =
  for (key, value) in headers:
    if key == name:
      return value
  ""

proc upstreamPath(baseUrl: string): string =
  var path = parseUri(baseUrl).path
  while path.endsWith("/"):
    path.setLen(path.len - 1)
  if path.len == 0:
    path = "/v1"
  path & "/chat/completions"

proc systemonePath*(baseUrl: string): string =
  ## DEC-19. The same rule as `upstreamPath` with the other endpoint: the base
  ## URL names where a provider lives, and kori appends the one path this door
  ## speaks. A base that already ends in `/systemone` keeps its own path, so both
  ## spellings in a config mean the thing the operator wrote.
  var path = parseUri(baseUrl).path
  while path.endsWith("/"):
    path.setLen(path.len - 1)
  if path.endsWith("/systemone"):
    return path
  if path.len == 0:
    path = "/v1"
  path & "/systemone"

proc closeQuietly(socket: AsyncSocket) =
  ## A socket whose connect never completed is not registered with the dispatcher,
  ## and closing it raises `File descriptor not registered`. That raise inside an
  ## async callback kills the process, so every close goes through here.
  if socket.isNil:
    return
  try:
    socket.close()
  except CatchableError:
    discard

proc dial(uri: Uri): Future[tuple[ok: bool, timedOut: bool,
                                  socket: AsyncSocket]] {.async.} =
  let socket = newAsyncSocket()
  let port =
    if uri.port.len > 0: Port(parseInt(uri.port))
    elif uri.scheme == "https": Port(443)
    else: Port(80)
  try:
    let connecting = socket.connect(uri.hostname, port)
    if not await withTimeout(connecting, ConnectDeadlineMs):
      closeQuietly(socket)
      return (false, true, nil)
    if connecting.failed:
      closeQuietly(socket)
      return (false, false, nil)
    # DEC-24. A gateway request head is a few hundred bytes on a fresh
    # connection, so Nagle would hold the tail until the ACK: the provider sees
    # our headers late and the caller pays it before the first token. A failure
    # here is ignored on purpose: the socket is connected and usable, and turning
    # a failed socket option into `conn_refused` would cool a healthy leg for 60 s.
    try:
      socket.setSockOpt(OptNoDelay, true, level = IPPROTO_TCP.cint)
    except CatchableError:
      discard
    (true, false, socket)
  except CatchableError:
    closeQuietly(socket)
    (false, false, nil)

# ------------------------------------------------------- credential refresh ---

proc persistOauth(gateway: Gateway, index: int): bool =
  ## SPEC §4 point 7. The rotated credential goes back into the same config file,
  ## atomically, with every other byte untouched. A read-only config (the container
  ## mounts it `:ro`) is not an error: the process serves the refreshed credential
  ## from memory and says so once on stderr.
  if gateway.configPath.len == 0:
    return false
  let leg = gateway.cfg.legs[index]
  var raw: string
  try:
    raw = readFile(gateway.configPath)
  except CatchableError as error:
    stderr.writeLine("kori: cannot read config back for leg '" & leg.name & "': " &
                     error.msg & " (serving the refreshed credential from memory)")
    return false
  let span = oauthBlockSpan(raw, leg.oauth.tokenUrl)
  if not span.found:
    stderr.writeLine("kori: cannot locate the oauth block for leg '" & leg.name &
                     "' in " & gateway.configPath &
                     " (serving the refreshed credential from memory)")
    return false
  let patched = raw[0 ..< span.open] &
                oauthBlockText(leg, gateway.oauth[index],
                               lineIndent(raw, span.open)) &
                raw[span.close + 1 .. ^1]
  if not writeFileAtomic(gateway.configPath, patched):
    stderr.writeLine("kori: cannot write " & gateway.configPath & " for leg '" &
                     leg.name &
                     "' (read-only?); serving the refreshed credential from memory")
    return false
  true

proc refreshLeg(gateway: Gateway, index: int): Future[RefreshOutcome] {.async.} =
  ## One form-encoded POST to the configured token endpoint, inside
  ## RefreshDeadlineMs once the connection is up. No token, refresh token or
  ## client secret is ever written to stderr, the log or an admin response.
  let leg = gateway.cfg.legs[index]
  let uri = parseUri(leg.oauth.tokenUrl)
  let isTls = uri.scheme == "https"
  var form = "grant_type=refresh_token"
  form.add "&refresh_token=" & encodeUrl(gateway.oauth[index].refreshToken, true)
  form.add "&client_id=" & encodeUrl(leg.oauth.clientId, true)
  if leg.oauth.clientSecret.len > 0:
    form.add "&client_secret=" & encodeUrl(leg.oauth.clientSecret, true)

  var connected: bool
  var dialTimedOut: bool
  var socket: AsyncSocket
  (connected, dialTimedOut, socket) = await dial(uri)
  if not connected:
    return RefreshOutcome(ok: false, timedOut: dialTimedOut,
      detail: (if dialTimedOut: "token endpoint dial timed out"
               else: "token endpoint connection refused"))
  try:
    var client = socket
    if isTls:
      gateway.ssl.wrapConnectedSocket(client, handshakeAsClient, uri.hostname)
    var head = "POST " & (if uri.path.len > 0: uri.path else: "/") & " HTTP/1.1\r\n"
    head.add "Host: " & uri.hostname
    if uri.port.len > 0:
      head.add ":" & uri.port
    head.add "\r\n"
    head.add "Content-Type: application/x-www-form-urlencoded\r\n"
    head.add "Accept: application/json\r\n"
    head.add "Content-Length: " & $form.len & "\r\n"
    head.add "Connection: close\r\n\r\n"

    # The budget starts once the connection is up, so connect and TLS keep their
    # own deadlines and a hung endpoint cannot pass for a slow provider (§4).
    let refreshDeadline = deadlineIn(RefreshDeadlineMs)
    let sendDeadline = if isTls: deadlineIn(TlsDeadlineMs) else: refreshDeadline
    if not await client.awaitSend(head, sendDeadline):
      return RefreshOutcome(ok: false, timedOut: isTls,
        detail: "token endpoint did not accept the request")
    if not await client.awaitSend(form, refreshDeadline):
      return RefreshOutcome(ok: false, timedOut: true,
        detail: "token endpoint timed out reading the request")

    var raw = ""
    var headDone = false
    while not headDone:
      if raw.len > MaxHeaderBytes:
        return RefreshOutcome(ok: false,
          detail: "token endpoint sent oversized headers")
      if raw.find("\r\n\r\n") >= 0:
        headDone = true
        break
      let got = await awaitRecv(client, 8192, refreshDeadline)
      case got.kind
      of rkData: raw.add got.data
      of rkTimeout:
        return RefreshOutcome(ok: false, timedOut: true,
          detail: "token endpoint timed out before headers")
      of rkEof, rkTruncated, rkError:
        return RefreshOutcome(ok: false,
          detail: "token endpoint closed before headers")

    let split = raw.find("\r\n\r\n")
    let (status, _) = parseHead(raw[0 ..< split])
    var payload = raw[split + 4 .. ^1]
    # Connection: close, so the body ends at EOF; the size is the only bound.
    while payload.len <= 1_048_576:
      let got = await awaitRecv(client, 16_384, refreshDeadline)
      if got.kind == rkData:
        payload.add got.data
      elif got.kind == rkTimeout:
        return RefreshOutcome(ok: false, timedOut: true,
          detail: "token endpoint timed out reading the body")
      else:
        break
    if status < 200 or status >= 300:
      return RefreshOutcome(ok: false, detail: "token endpoint answered " & $status)
    var node: JsonNode
    try:
      node = parseJson(payload)
    except CatchableError:
      return RefreshOutcome(ok: false,
        detail: "token endpoint answered with non-JSON")
    if node.kind != JObject:
      return RefreshOutcome(ok: false,
        detail: "token endpoint answered with non-object JSON")
    let access = node{"access_token"}
    if access == nil or access.kind != JString or access.getStr().len == 0:
      return RefreshOutcome(ok: false,
        detail: "token answer carried no access_token")

    gateway.oauth[index].accessToken = access.getStr()
    let rotated = node{"refresh_token"}
    if rotated != nil and rotated.kind == JString and rotated.getStr().len > 0:
      gateway.oauth[index].refreshToken = rotated.getStr()
    let expiresIn = node{"expires_in"}
    if expiresIn != nil and expiresIn.kind == JInt and expiresIn.getInt() > 0:
      gateway.oauth[index].expiresAt = epochTime() + expiresIn.getInt().float
    else:
      gateway.oauth[index].expiresAt = 0
    discard gateway.persistOauth(index)
    RefreshOutcome(ok: true)
  except CatchableError as error:
    RefreshOutcome(ok: false, detail: "token endpoint unusable: " & error.msg)
  finally:
    closeQuietly(socket)

proc refreshIfNeeded(gateway: Gateway, index: int,
                     force: bool): Future[RefreshOutcome] {.async.} =
  ## Single flight: the first request that needs a refresh makes the call and
  ## every other one waits on the same future, so eight concurrent requests cost
  ## one token call, not eight.
  let leg = gateway.cfg.legs[index]
  if not leg.hasOauth:
    return RefreshOutcome(ok: true)
  if not force:
    let expiresAt = gateway.oauth[index].expiresAt
    if expiresAt <= 0:
      # No expiry in the config: nothing says the token is stale, so only a 401
      # is allowed to force a refresh.
      return RefreshOutcome(ok: true)
    if epochTime() < expiresAt - leg.oauth.refreshSkewSeconds.float:
      return RefreshOutcome(ok: true)
  if gateway.oauth[index].inFlight != nil:
    return await gateway.oauth[index].inFlight
  let pending = gateway.refreshLeg(index)
  gateway.oauth[index].inFlight = pending
  var outcome: RefreshOutcome
  try:
    outcome = await pending
  finally:
    gateway.oauth[index].inFlight = nil
  outcome

proc refreshReason(outcome: RefreshOutcome): string =
  if outcome.timedOut: TokenRefreshTimeout else: TokenRefreshFailed

proc bearerFor(gateway: Gateway, index: int, keyIndex = 0): string =
  ## An oauth leg sends its live access token; a pooled leg sends the entry the
  ## rotation chose; a leg with one `api_key` is a pool of one.
  let leg = gateway.cfg.legs[index]
  if leg.hasOauth:
    return gateway.oauth[index].accessToken
  if leg.apiKeys.len > 0:
    if keyIndex >= 0 and keyIndex < leg.apiKeys.len:
      return leg.apiKeys[keyIndex]
    return ""
  leg.apiKey

proc pickKeyIndex*(gateway: Gateway, index: int, now: float): int =
  ## The pool entry this dial should use. -1 means every key in the pool is
  ## cooling, so the leg cannot be dialled at all and the walk moves on without a
  ## cooldown on the leg itself.
  let leg = gateway.cfg.legs[index]
  if leg.apiKeys.len == 0:
    return 0
  if leg.apiKeys.len == 1:
    return 0
  let runtime = gateway.legs[index]
  if runtime.keyIndex >= 0 and runtime.keyIndex < leg.apiKeys.len and
     (runtime.keyCooling.len <= runtime.keyIndex or
      runtime.keyCooling[runtime.keyIndex] <= now):
    return runtime.keyIndex
  for key in 0 ..< leg.apiKeys.len:
    if runtime.keyCooling.len <= key or runtime.keyCooling[key] <= now:
      return key
  -1

proc coolKey*(gateway: Gateway, index, keyIndex: int, reason: string): bool =
  ## A dead credential is not a dead leg: one pool entry is skipped for its own
  ## cooldown and the leg stays available. Returns whether another live key is
  ## left to try, so the caller knows to dial again instead of failing over.
  ## A leg with a pool of one has nothing to rotate to and keeps the leg-level
  ## cooldown it always had.
  let leg = gateway.cfg.legs[index]
  if leg.apiKeys.len <= 1:
    return false
  let cooldown =
    if reason in [TokenQuota429, TokenBilling402]: CapacityCooldownS
    else: AvailabilityCooldownS
  let now = epochTime()
  var runtime = addr gateway.legs[index]
  if runtime.keyCooling.len != leg.apiKeys.len:
    runtime.keyCooling = newSeq[float](leg.apiKeys.len)
  if keyIndex >= 0 and keyIndex < runtime.keyCooling.len:
    runtime.keyCooling[keyIndex] = now + cooldown
  runtime.keyIndex = -1
  gateway.pickKeyIndex(index, now) >= 0

proc isRetryable*(reason: string): bool =
  ## The classes where dialling the same leg again can plausibly answer: a refused
  ## connection, a dial or header deadline, an upstream 5xx. A 401 rotates a key
  ## instead, and a quota 429, a missing session, a dead model and a caller error
  ## are all decided, so retrying them only spends time.
  reason in [TokenConnRefused, TokenDialTimeout, TokenHeaderTimeout,
             TokenUpstream5xx]

proc retryPauseMs*(attempt: int, jitterSeed: int): int =
  ## Doubling from RetryBaseMs up to RetryCeilingMs, plus up to a quarter of the
  ## pause as jitter so a fleet of callers does not resynchronise on one leg.
  var pause = RetryBaseMs
  for _ in 1 .. attempt:
    pause = pause * 2
    if pause >= RetryCeilingMs:
      pause = RetryCeilingMs
      break
  if pause > RetryCeilingMs:
    pause = RetryCeilingMs
  let span = pause div 4
  if span <= 0:
    return pause
  pause + (abs(jitterSeed) mod (span + 1))

# ------------------------------------------------------------------ attempts ---

type
  UpstreamHeadResult = object
    ok: bool
    reason: string
    status: int
    headers: seq[(string, string)]
    reader: UpstreamReader
    headerMs: int
    retryAfterS: int

proc exchangeUpstreamHead(gateway: Gateway, client: AsyncSocket,
                          request: Caller, uri: Uri, path, accept: string,
                          extraHeaders: seq[(string, string)], bearer: string,
                          headerWindowMs: int,
                          totalDeadline: float): Future[UpstreamHeadResult] {.async.} =
  ## Shared upstream request-head/body send and response-head read for both the
  ## chat and System One doors. Takes `request: Caller` (not `body: string`) so
  ## the body buffer is never copied into the async frame.
  let bodyLen = request.body.len
  let isTls = uri.scheme == "https"
  if isTls:
    gateway.ssl.wrapConnectedSocket(client, handshakeAsClient, uri.hostname)

  var head = "POST " & path & " HTTP/1.1\r\n"
  head.add "Host: " & uri.hostname
  if uri.port.len > 0:
    head.add ":" & uri.port
  head.add "\r\n"
  head.add "Content-Type: application/json\r\n"
  head.add "Content-Length: " & $bodyLen & "\r\n"
  head.add "Accept: " & accept & "\r\n"
  head.add "Connection: close\r\n"
  var hasAuthorization = false
  for (name, value) in extraHeaders:
    if name.toLowerAscii() == "authorization":
      hasAuthorization = true
    head.add name & ": " & value & "\r\n"
  if bearer.len > 0 and not hasAuthorization:
    head.add "Authorization: Bearer " & bearer & "\r\n"
  head.add "\r\n"

  # The head send drives the TLS handshake, so its deadline is the TLS one.
  let handshakeDeadline =
    if isTls: deadlineIn(TlsDeadlineMs)
    else: deadlineIn(gateway.cfg.headerNonStreamMs)
  if not await client.awaitSend(head, handshakeDeadline):
    result.reason = if isTls: TokenDialTimeout else: TokenConnRefused
    return
  if bodyLen > 0:
    if not await client.awaitSend(request.body, totalDeadline):
      result.reason = TokenConnRefused
      return

  # ---- response headers: the end of the failover window (§3b.2) ----
  let headerSentAt = epochTime()
  let headerDeadline = deadlineIn(headerWindowMs)
  var raw = ""
  while true:
    if raw.len > MaxHeaderBytes:
      result.reason = TokenUpstream5xx
      return
    if raw.find("\r\n\r\n") >= 0:
      break
    let got = await awaitRecv(client, 8192, headerDeadline)
    case got.kind
    of rkData: raw.add got.data
    of rkTimeout:
      result.reason = TokenHeaderTimeout
      return
    of rkEof, rkTruncated, rkError:
      result.reason = TokenConnRefused
      return

  let split = raw.find("\r\n\r\n")
  let (status, headers) = parseHead(raw[0 ..< split])
  let leftover = raw[split + 4 .. ^1]
  # DEC-26. The measurement the plan asked for: body sent to first byte of the
  # response head. Only the answering leg records one, so a failed leg leaves it
  # unknown rather than reporting a wait it did not finish.
  result.headerMs = max(0, int((epochTime() - headerSentAt) * 1000.0))
  let retryHeader = headerValue(headers, "retry-after")
  if retryHeader.len > 0:
    try:
      let seconds = parseInt(retryHeader.strip())
      if seconds >= 0:
        result.retryAfterS = seconds
    except ValueError:
      discard
  if status == 0:
    result.reason = TokenUpstream5xx
    return

  var reader = UpstreamReader(socket: client, buf: leftover, mode: bmEof)
  let transferEncoding = headerValue(headers, "transfer-encoding").toLowerAscii()
  let contentLength = headerValue(headers, "content-length")
  if transferEncoding.contains("chunked"):
    reader.mode = bmChunked
  elif contentLength.len > 0:
    try:
      reader.mode = bmLength
      reader.remaining = parseInt(contentLength)
    except ValueError:
      reader.mode = bmEof

  result.ok = true
  result.status = status
  result.headers = headers
  result.reader = reader

proc attemptLeg(gateway: Gateway, request: Caller, leg: Leg, bearer: string,
                stream: bool, totalDeadline: float,
                aliasMapped = false): Future[AttemptOutcome] {.async.} =
  ## One leg, one attempt, and the caller's response written from here when the
  ## attempt produced one. The failover window ends when response headers arrive
  ## (§3b.2), so everything below that line either serves or aborts.
  ##
  ## The bytes to send live in `request.body`: a `string` parameter here would be
  ## copied into this frame's closure and kept for as long as the dial takes.
  result.status = 502
  let bodyLen = request.body.len
  let uri = parseUri(leg.baseUrl)

  var connected: bool
  var dialTimedOut: bool
  var socket: AsyncSocket
  (connected, dialTimedOut, socket) = await dial(uri)
  if not connected:
    result.kind = akFailed
    result.reason = if dialTimedOut: TokenDialTimeout else: TokenConnRefused
    return

  # §3b.2: once headers from a leg have reached the caller, this request is bound
  # to that leg. `headersSent` is what makes the exception handler below able to
  # tell a broken leg from a caller that went away after the answer started.
  var headersSent = false

  try:
    result.headerWindowMs =
      if stream: streamHeaderDeadlineMs(gateway.cfg.headerStreamBaseMs,
                                        gateway.cfg.headerStreamPerKiBMs,
                                        gateway.cfg.headerStreamMaxMs, bodyLen)
      else: gateway.cfg.headerNonStreamMs
    let headRes = await gateway.exchangeUpstreamHead(
      socket, request, uri, upstreamPath(leg.baseUrl),
      (if stream: "text/event-stream" else: "application/json"),
      leg.headers, bearer, result.headerWindowMs, totalDeadline)
    result.headerMs = headRes.headerMs
    result.retryAfterS = headRes.retryAfterS
    if not headRes.ok:
      result.kind = akFailed
      result.reason = headRes.reason
      return

    let status = headRes.status
    let headers = headRes.headers
    var reader = headRes.reader

    if not isSuccessStatus(status):
      # Read the body only when classification needs it, or when the caller will
      # receive it unchanged. 401 and 5xx fail over on the status alone.
      var errorBody = ""
      if status == 400 or status == 429 or status < 500:
        let budget = totalDeadline
        while true:
          let slice = await reader.readSlice(budget)
          if slice.kind == rkData:
            errorBody.add slice.data
            if errorBody.len > MaxBodyBytes:
              break
          elif slice.kind == rkTimeout:
            if status < 500 and status != 400 and status != 429:
              break
            break
          else:
            break

      let token = failureToken(status, errorBody, aliasMapped)
      if token.len > 0:
        result.kind = akFailed
        result.reason = token
        # DEC-26: a rate limit is the one failure whose own words are useful to
        # the caller. Keep them so the last leg can pass the 429 through.
        if token == TokenRateLimited:
          result.passthroughBody = errorBody
          result.status = status
        return
      # §3.3: any other 4xx is the caller's problem. Returned unchanged.
      let contentType = headerValue(headers, "content-type")
      headersSent = true
      await request.sendFull(status,
        (if contentType.len > 0: contentType else: "application/json"), errorBody)
      result.kind = akPassthrough
      result.status = status
      return

    # ---- a successful response: the request is bound to this leg ----
    let contentType = headerValue(headers, "content-type")
    if stream:
      let outgoingType =
        if contentType.len > 0: contentType else: "text/event-stream"
      var streamHeaders: HttpHeaders
      streamHeaders["Content-Type"] = outgoingType
      streamHeaders["Cache-Control"] = "no-cache"
      # The transport frames the chunks and writes the terminal `0\r\n\r\n`.
      var callerStream = request.wire.startStream(status, streamHeaders)
      headersSent = true
      # The status the caller already has; the log must not report the 502 default
      # just because a write failed later.
      result.status = status
      var tokensIn: Option[int]
      var tokensOut: Option[int]
      var aborted = false
      var sawDone = false
      let needsDone = contentType.contains("event-stream")
      while true:
        let slice = await reader.readSlice(deadlineIn(ChunkIdleMs))
        case slice.kind
        of rkData:
          scanStreamUsage(slice.data, tokensIn, tokensOut)
          if slice.data.contains("[DONE]"):
            sawDone = true
          if not callerStream.writeChunk(slice.data):
            # False is the only signal the transport gives that the caller left.
            aborted = true
            break
        of rkEof:
          break
        of rkTruncated, rkTimeout, rkError:
          aborted = true
          break
      # An event stream that closes without its terminator was cut short: the
      # caller gets the structured signal (§5.3 R9), never a silent half answer.
      if not aborted and needsDone and not sawDone:
        aborted = true
      if aborted:
        # §5.3 R9: exactly one SSE error event, then the stream closes. No second
        # provider, ever, in this request.
        callerStream.writeChunk(
          sseErrorEvent(TokenMidStreamAbort, "upstream stream ended after the first byte"))
        callerStream.finish()
        result.kind = akAborted
        result.status = status
        result.reason = TokenMidStreamAbort
        result.tokensIn = tokensIn
        result.tokensOut = tokensOut
        return
      callerStream.finish()
      result.kind = akServed
      result.status = status
      result.tokensIn = tokensIn
      result.tokensOut = tokensOut
      return

    # Non-streaming: buffer, then answer. Headers are already in, so no failover.
    var payload = ""
    var aborted = false
    while true:
      let slice = await reader.readSlice(totalDeadline)
      case slice.kind
      of rkData:
        payload.add slice.data
        if payload.len > MaxBodyBytes:
          break
      of rkEof:
        break
      of rkTruncated, rkTimeout, rkError:
        aborted = true
        break
    let (tokensIn, tokensOut) = usageTokens(payload)
    if aborted and payload.len == 0:
      # T-A3d: nothing reached the caller and no failover is allowed, so the
      # caller gets a status it can act on and the log names no reason.
      await request.sendErrorBody(504,
        allLegsFailedBody("upstream_body_timeout"))
      result.kind = akTerminal
      result.status = 504
      return
    await request.sendFull(status,
      (if contentType.len > 0: contentType else: "application/json"), payload)
    headersSent = true
    if aborted:
      result.kind = akAborted
      result.status = status
      result.reason = TokenMidStreamAbort
      result.tokensIn = tokensIn
      result.tokensOut = tokensOut
      return
    result.kind = akServed
    result.status = status
    result.tokensIn = tokensIn
    result.tokensOut = tokensOut
  except CatchableError:
    # A socket error after headers were written is the caller leaving mid-answer:
    # the leg already produced the response and the write is what failed. A socket
    # error before anything reached the caller is an unusable leg. The closed
    # vocabulary has no other token for the second case, and `conn_refused` is the
    # honest one: the connection could not be established.
    if headersSent:
      result.kind = akAborted
      result.reason = TokenCallerFault
    else:
      result.kind = akFailed
      result.reason = TokenConnRefused
  finally:
    closeQuietly(socket)

# -------------------------------------------------------------------- proxy ---

proc handleChat*(gateway: Gateway, request: Caller): Future[void] {.async.} =
  let started = epochTime()
  let totalDeadline = deadlineIn(TotalNonStreamMs)
  let facts = chatFacts(request.body)
  let stream = facts.stream

  # R10: a stream asks the leg to report usage, and the key is added only when the
  # caller sent none. `forwarded` is the caller's own request unless those bytes
  # actually change, so a request that needs no edit is never copied.
  var forwarded = request
  if stream and needsIncludeUsage(request.body):
    forwarded = request.withBody(injectIncludeUsage(request.body))

  # Item 2: a `kori/<alias>` model is a gateway name resolved per leg, so one
  # caller name can reach providers that do not share model ids.
  let callerModel = facts.model
  let alias = aliasOf(callerModel)

  var chain = Chain()
  var status = 502
  var route = ""
  var terminalAbort = false
  var abortReason = ""
  var tokensIn: Option[int]
  var tokensOut: Option[int]
  var answered = false
  var hardStop = ""
  var hardStopDetail = ""

  # Item 4: the caller's effort, read once from the bytes that reach the legs.
  # Empty means the caller named none, and then nothing here changes the body.
  let callerEffort = facts.effort
  var effortSkips = 0
  var dials = 0
  var effortClampedLog = ""
  # Item (cost): the id the answering leg was actually sent, so the price lookup
  # uses the provider's model and not the caller's alias.
  var servedModel = ""
  # DEC-26. Facts the response and the log both need.
  var headerMs = -1
  var legsCooling = -1
  var retryAfterS = -1
  var terminalReason = ""
  var lastRateBody = ""
  var lastRateStatus = 429
  var lastRateS = -1
  let singleLeg = gateway.enabledLegCount() == 1
  let promptKib = forwarded.body.len div 1024

  var aliasKnown = false
  if alias.isSome and not aliasTooLong(alias.get):
    for leg in gateway.cfg.legs:
      if leg.aliases.hasKey(alias.get):
        aliasKnown = true
        break
  if alias.isSome and aliasTooLong(alias.get):
    # Item 3: bounded here, before any leg is touched. The body is fixed text, so
    # an oversized model string is never echoed back at the caller.
    await request.sendErrorBody(400, aliasTooLongBody())
    status = 400
    answered = true
    chain.firstReason = TokenAliasTooLong
  elif alias.isSome and gateway.modelDisabled(alias.get):
    # DEC-27. The alias exists and the operator switched it off, which is a
    # different fact from a name no leg maps.
    await request.sendErrorBody(400, aliasDisabledBody(alias.get))
    status = 400
    answered = true
    chain.firstReason = TokenAliasDisabled
  elif alias.isSome and not aliasKnown:
    # No leg in the config maps this name: a client error with a body that says
    # so, not a 500 and not a walk that ends in an all-legs-failed 502.
    await request.sendErrorBody(400, unknownAliasBody(alias.get))
    status = 400
    answered = true
    chain.firstReason = TokenUnknownAlias

  let order = gateway.pickOrder()
  if not answered and order.len == 0:
    # DEC-26. No dial at all (D12.3's third sentence), and an honest answer: what
    # the caller can do (wait) and for how long. Nothing here names a leg.
    let summary = gateway.coolingSummary(epochTime())
    route = ""
    status = 503
    answered = true
    if summary.enabled == 0:
      terminalReason = "no_leg_enabled"
      legsCooling = 0
      await request.sendErrorBody(503, noLegEnabledBody())
    else:
      terminalReason = "all_legs_cooling"
      legsCooling = summary.cooling
      retryAfterS = max(summary.retryAfterS, 1)
      await request.sendErrorBodyWithHeaders(503,
        allLegsCoolingBody(retryAfterS), @[("Retry-After", $retryAfterS)])

  if not answered:
    for position, index in order:
      let leg = gateway.cfg.legs[index]
      # Item 2: a leg with no mapping for this alias is skipped. No dial, no
      # cooldown, no half-open probe, and the reason the log carries names it.
      if alias.isSome and not leg.aliases.hasKey(alias.get):
        chain.lastReason = TokenAliasUnmapped
        if chain.firstReason.len == 0:
          chain.firstReason = TokenAliasUnmapped
          chain.firstFrom = leg.name
          chain.availability = true
        if position + 1 < order.len:
          gateway.recordEvent(leg.name, gateway.cfg.legs[order[position + 1]].name,
                              TokenAliasUnmapped)
        continue
      # Item 4: a leg whose ceiling has nothing at or below the caller's value
      # cannot serve this request at any level the caller agreed to. It is
      # skipped the same way an unmapped alias is: no dial, no cooldown, no
      # half-open probe, and the walk moves to the next leg.
      let effortChoice = decideEffort(leg, callerEffort)
      if effortChoice.skip:
        inc effortSkips
        chain.lastReason = TokenEffortUnsupported
        if chain.firstReason.len == 0:
          chain.firstReason = TokenEffortUnsupported
          chain.firstFrom = leg.name
          chain.availability = true
        if position + 1 < order.len:
          gateway.recordEvent(leg.name, gateway.cfg.legs[order[position + 1]].name,
                              TokenEffortUnsupported)
        continue
      # §4: a credential that cannot be refreshed stops the request here. Nothing
      # is dialled, nothing is failed over, no stale bearer leaves the process.
      if leg.hasOauth:
        let ready = await gateway.refreshIfNeeded(index, force = false)
        if not ready.ok:
          hardStop = refreshReason(ready)
          hardStopDetail = ready.detail
          route = leg.name
          break
      gateway.markAttempted(index)
      inc dials
      route = leg.name
      # DEC-10: a leg that names a model gets that id, and only that leg does. An
      # alias request resolves per leg instead: a leg's static `model` does not
      # stand in for a missing alias mapping, it is only the non-alias default.
      #
      # Each rewrite is asked for only when it would change a byte: a leg sent
      # the caller's own model id, with nothing clamped, is handed the caller's
      # body itself instead of a copy of it.
      let rewriteTo =
        if alias.isSome: leg.aliases[alias.get]
        elif leg.hasModel: leg.model
        else: callerModel
      servedModel = rewriteTo
      # Item 4: a clamped value is rewritten in place, textually, so every other
      # byte the caller sent still reaches the leg. A clamp is recorded against
      # the leg that answers, so a clamp on a leg that then failed is replaced by
      # whatever the next leg decided.
      effortClampedLog =
        if effortChoice.clamped: callerEffort & ">" & effortChoice.sent
        else: ""
      # The leg's bytes are built only when a byte changes. Binding the caller's
      # own body to a local would copy it (Nim strings are values), so the
      # untouched case stays a reference to `forwarded` and `attemptLeg` reads it
      # from there, while the edited case pays exactly the edits it asked for.
      var legRequest: Caller
      if rewriteTo == callerModel and not effortChoice.clamped:
        legRequest = forwarded
      else:
        var bytes: string
        if rewriteTo != callerModel:
          bytes = rewriteModel(forwarded.body, rewriteTo)
          if effortChoice.clamped:
            bytes = rewriteTopLevelString(bytes, "reasoning_effort",
                                          effortChoice.sent)
        else:
          bytes = rewriteTopLevelString(forwarded.body, "reasoning_effort",
                                        effortChoice.sent)
        legRequest = forwarded.withBody(move bytes)
      # P1: one leg may be dialled more than once. A dead key in the pool rotates
      # before the leg is blamed, a retryable transport failure gets the leg's
      # `retries` extra dials, and a 401 on an oauth leg buys one forced refresh.
      # Every path is bounded by the pool length, the retry ceiling or a flag, so
      # no request can loop here.
      var keyIndex = gateway.pickKeyIndex(index, epochTime())
      if keyIndex < 0:
        # Every key in the pool is cooling. Nothing is dialled and the leg itself
        # is not put on a cooldown: its credentials are, which is a different fact.
        chain.lastReason = TokenAuth401
        if chain.firstReason.len == 0:
          chain.firstReason = TokenAuth401
          chain.firstFrom = leg.name
          chain.availability = true
        if position + 1 < order.len:
          gateway.recordEvent(leg.name, gateway.cfg.legs[order[position + 1]].name,
                              TokenAuth401)
        continue
      var rotations = 0
      var oauthRetried = false
      var retriesUsed = 0
      # §3.2 half-open probe: exactly one dial may leave for a cooling leg, and the
      # latch is taken here, after every skip that dials nothing, so no `continue`
      # above it can leave the latch on with no reset behind it.
      let probing = gateway.legs[index].coolingUntil > 0
      if probing:
        gateway.legs[index].probeInFlight = true
      # The bytes this leg is sent, built once for the leg and reused across its
      # retries and key rotations. A leg handed the caller's own model id gets the
      # caller's request itself, so the common case allocates nothing here.
      var outcome: AttemptOutcome
      block legDials:
        while true:
          outcome = await gateway.attemptLeg(legRequest, leg,
                                             gateway.bearerFor(index, keyIndex),
                                             stream, totalDeadline,
                                             alias.isSome)
          if outcome.kind != akFailed:
            break legDials
          # A 401 from an oauth leg buys one forced refresh and one more dial, then
          # it is classified exactly as before. Never a loop.
          if outcome.reason == TokenAuth401 and leg.hasOauth and not oauthRetried:
            oauthRetried = true
            let retried = await gateway.refreshIfNeeded(index, force = true)
            if not retried.ok:
              hardStop = refreshReason(retried)
              hardStopDetail = retried.detail
              break legDials
            continue
          # A dead key is a dead credential, not a dead leg: rotate within the pool
          # until its live entries are spent, and only then blame the leg. A spent
          # balance is per credential, the same as a spent quota.
          if outcome.reason in [TokenAuth401, TokenQuota429, TokenBilling402] and
             leg.apiKeys.len > 1 and rotations + 1 < leg.apiKeys.len:
            inc rotations
            if gateway.coolKey(index, keyIndex, outcome.reason):
              let nextKey = gateway.pickKeyIndex(index, epochTime())
              if nextKey >= 0:
                keyIndex = nextKey
                continue
            break legDials
          # A retryable transport failure gets `retries` more dials on this leg.
          # Default 0: a config that does not ask for retries keeps 0.6.1's rule
          # that failover is the only retry.
          if retriesUsed < leg.retries and isRetryable(outcome.reason):
            inc retriesUsed
            await sleepAsync(retryPauseMs(retriesUsed, int(epochTime() * 1000.0)))
            continue
          break legDials
      if probing:
        gateway.legs[index].probeInFlight = false
      if hardStop.len > 0:
        break

      case outcome.kind
      of akFailed:
        gateway.startCooldown(index, outcome.reason, outcome.headerWindowMs,
                              singleLeg, outcome.retryAfterS)
        chain.lastReason = outcome.reason
        if chain.firstReason.len == 0:
          chain.firstReason = outcome.reason
          chain.firstFrom = leg.name
          if outcome.reason in [TokenQuota429, TokenBilling402]:
            chain.capacity = true
          else:
            chain.availability = true
        if outcome.reason == TokenRateLimited and outcome.passthroughBody.len > 0:
          # DEC-26. Keep the last 429 in the walk. If no leg serves, the caller
          # gets the provider's own 429 back instead of a fabricated 502.
          lastRateBody = outcome.passthroughBody
          lastRateStatus = outcome.status
          lastRateS = outcome.retryAfterS
        if position + 1 < order.len:
          gateway.recordEvent(leg.name, gateway.cfg.legs[order[position + 1]].name,
                              outcome.reason)
      of akServed, akAborted, akPassthrough, akTerminal:
        status = outcome.status
        terminalAbort = outcome.kind == akAborted
        if terminalAbort:
          abortReason = outcome.reason
        tokensIn = outcome.tokensIn
        tokensOut = outcome.tokensOut
        if outcome.headerMs >= 0:
          headerMs = outcome.headerMs
        # A caller that hung up still got a live answer from a live leg, so the
        # leg is marked served: the abort is the caller's fault, not the leg's.
        if outcome.kind != akTerminal:
          gateway.markServed(index, int((epochTime() - started) * 1000.0))
        answered = true
        break

  if hardStop.len > 0:
    # §4: loud on stderr, one 502 to the caller, and no answer from an expired
    # credential. The detail never carries a token.
    stderr.writeLine("kori: credential refresh failed for route '" & route & "': " &
                     hardStopDetail)
    await request.sendErrorBody(502, credentialRefreshBody(hardStop, hardStopDetail))
    status = 502
    tokensIn = none(int)
    tokensOut = none(int)
    answered = true

  let effortStop = effortStopWithoutDial(dials, effortSkips)
  if not answered and effortStop and hardStop.len == 0:
    # Item 4: the value the caller asked for is what ended this request: no leg
    # was dialled and at least one was skipped for its ceiling. A walk that also
    # skipped an unmapped alias lands here too, because those skips are counted
    # separately instead of being compared with the walk length. A 400 with a
    # body that names the value, the same shape an unknown alias gets, and no
    # cooldown was started. A leg that was really dialled and failed keeps the
    # 502 below.
    route = gateway.cfg.legs[^1].name
    await request.sendErrorBody(400, effortUnsupportedBody(callerEffort))
    status = 400
    tokensIn = none(int)
    tokensOut = none(int)
    answered = true

  if not answered and lastRateBody.len > 0:
    # DEC-26. The walk ended on a plain 429: return the provider's own body and
    # its own Retry-After, not an all-legs-failed 502.
    var extra: seq[(string, string)]
    if lastRateS >= 0:
      extra.add ("Retry-After", $lastRateS)
    await request.sendErrorBodyWithHeaders(lastRateStatus, lastRateBody, extra)
    status = lastRateStatus
    retryAfterS = lastRateS
    terminalReason = TokenRateLimited
    tokensIn = none(int)
    tokensOut = none(int)
    answered = true

  if not answered:
    # §5.5: one 502 whatever the legs returned, carrying the terminal reason.
    let message = if chain.lastReason.len > 0: chain.lastReason else: "all_legs_failed"
    await request.sendErrorBody(502, allLegsFailedBody(message))
    status = 502
    tokensIn = none(int)
    tokensOut = none(int)

  gateway.requests.inc
  if tokensIn.isSome:
    gateway.tokensInTotal += tokensIn.get
  if tokensOut.isSome:
    gateway.tokensOutTotal += tokensOut.get
  # Galih's LOW from the 0.6.1 gate: an effort skip followed by a credential 502
  # used to move no availability counter, because the effort stop was decided from
  # the dial count alone. The suppression belongs to the answer the caller got, so
  # it is keyed on the 400 and not on the skip: the 502 that a broken credential
  # produced is an availability failure and is counted here.
  let suppressAvailability = effortStop and status == 400
  if countsTowardAvailability(chain.availability, suppressAvailability):
    gateway.failoverAvailability.inc
  if chain.capacity:
    gateway.failoverCapacity.inc

  # §5.1: `failover_reason` is the first reason the request met, with the abort
  # that the caller actually saw as the one override (D9.2, D10.1). A caller that
  # hung up before the answer finished is named as itself (`caller_fault`), not as
  # `mid_stream_abort`: the leg was healthy, and a push of abandoned requests must
  # not read as a provider going bad. A request that never failed over keeps the
  # empty string, which is the binding answer for this field. A hard stop is not a
  # failover: nothing was abandoned, so `failover_from` stays empty.
  let logReason =
    if hardStop.len > 0: hardStop
    elif terminalAbort and abortReason.len > 0: abortReason
    elif terminalAbort: TokenMidStreamAbort
    elif terminalReason.len > 0: terminalReason
    else: chain.firstReason

  let latencyMs = int((epochTime() - started) * 1000.0)
  # The price lookup uses the id the answering leg was sent, then the config's
  # catch-all. An answer with no token count is left unpriced, never estimated.
  let costUsd =
    if gateway.cfg.prices.len == 0: none(float)
    else: requestCost(gateway.cfg, servedModel, tokensIn, tokensOut)
  gateway.metrics.recordMetrics(route, status, latencyMs, logReason)
  if costUsd.isSome:
    gateway.costUsdTotal += costUsd.get
    inc gateway.costUsdKnown
  gateway.recordRequestLog(requestLogLine(
      ts = nowStamp(),
      route = route,
      status = status,
      latencyMs = latencyMs,
      tokensIn = tokensIn,
      tokensOut = tokensOut,
      failoverFrom = (if hardStop.len > 0: "" else: chain.firstFrom),
      failoverReason = logReason,
      stream = stream,
      # The caller's own string, prefix included, so the line says what was
      # asked for while `route` keeps saying which leg answered.
      alias = (if alias.isSome: aliasLogValue(alias.get) else: ""),
      # Empty unless the answering leg pulled the effort down, so a request that
      # never clamped keeps the nine keys it had before this feature.
      effortClamped = effortClampedLog,
      # Absent on a model the config does not price: "not priced" is not "$0.00".
      costUsd = costUsd,
      promptKib = promptKib,
      headerMs = headerMs,
      legsCooling = legsCooling,
      retryAfterS = retryAfterS))

# ------------------------------------------------------------- systemone ---

proc attemptSystemone(gateway: Gateway, request: Caller, leg: SystemoneLeg,
                      totalDeadline: float): Future[AttemptOutcome] {.async.} =
  ## DEC-19. One System One leg, one attempt, no retry and no key pool: the body
  ## goes upstream with exactly one field changed (the model id) and whatever the
  ## provider answers is written back untouched. A response is forwarded when it
  ## arrives, so there is no failover window after the caller has seen a byte.
  result.status = 502
  let uri = parseUri(leg.baseUrl)

  var connected: bool
  var dialTimedOut: bool
  var socket: AsyncSocket
  (connected, dialTimedOut, socket) = await dial(uri)
  if not connected:
    result.kind = akFailed
    result.reason = if dialTimedOut: TokenDialTimeout else: TokenConnRefused
    return

  var headersSent = false
  try:
    result.headerWindowMs = gateway.cfg.headerNonStreamMs
    let headRes = await gateway.exchangeUpstreamHead(
      socket, request, uri, systemonePath(leg.baseUrl), "application/json",
      leg.headers, leg.apiKey, result.headerWindowMs, totalDeadline)
    result.headerMs = headRes.headerMs
    result.retryAfterS = headRes.retryAfterS
    if not headRes.ok:
      result.kind = akFailed
      result.reason = headRes.reason
      return

    let status = headRes.status
    let headers = headRes.headers
    var reader = headRes.reader

    # A decision is one small JSON answer, so the body is buffered either way:
    # the log needs the token counts, and a caller that gets an error gets the
    # provider's own words rather than a summary.
    var payload = ""
    var aborted = false
    while true:
      let slice = await reader.readSlice(totalDeadline)
      case slice.kind
      of rkData:
        payload.add slice.data
        if payload.len > MaxBodyBytes:
          break
      of rkEof:
        break
      of rkTruncated, rkTimeout, rkError:
        aborted = true
        break

    let contentType = headerValue(headers, "content-type")

    if not isSuccessStatus(status):
      # The chat door's own failure classes, with one addition this door needs:
      # a provider that says it does not take this model is a bad leg, not a bad
      # caller, so the walk moves on instead of handing the caller a 400 that
      # names a model they never chose.
      var token = failureToken(status, payload)
      if token.len == 0 and systemoneUnsupportedBody(payload):
        token = TokenModelGone
      if token.len > 0:
        result.kind = akFailed
        result.reason = token
        return
      headersSent = true
      await request.sendFull(status,
        (if contentType.len > 0: contentType else: "application/json"), payload)
      result.kind = akPassthrough
      result.status = status
      return

    if aborted and payload.len == 0:
      await request.sendErrorBody(504, allLegsFailedBody("upstream_body_timeout"))
      result.kind = akTerminal
      result.status = 504
      return

    await request.sendFull(status,
      (if contentType.len > 0: contentType else: "application/json"), payload)
    headersSent = true
    let (tokensIn, tokensOut) = systemoneUsage(payload)
    result.tokensIn = tokensIn
    result.tokensOut = tokensOut
    if aborted:
      result.kind = akAborted
      result.status = status
      result.reason = TokenMidStreamAbort
      return
    result.kind = akServed
    result.status = status
  except CatchableError:
    if headersSent:
      result.kind = akAborted
      result.reason = TokenCallerFault
    else:
      result.kind = akFailed
      result.reason = TokenConnRefused
  finally:
    closeQuietly(socket)

proc handleSystemone*(gateway: Gateway, request: Caller): Future[void] {.async.} =
  ## DEC-19. `POST /v1/systemone`: a passthrough for a decision request. The one
  ## edit is the top-level `model`, replaced with the leg's configured id; every
  ## other byte the caller sent reaches the provider. No streaming (System One is
  ## one JSON answer), no retry, no key pool, no second protocol path.
  let started = epochTime()
  let totalDeadline = deadlineIn(TotalNonStreamMs)

  var status = 502
  var route = ""
  var terminalAbort = false
  var abortReason = ""
  var tokensIn: Option[int]
  var tokensOut: Option[int]
  var answered = false
  var servedModel = ""
  var firstFrom = ""
  var firstReason = ""
  var headerMs = -1
  var legsCooling = -1
  var retryAfterS = -1
  var terminalReason = ""
  var lastRateBody = ""
  var lastRateStatus = 429
  var lastRateS = -1
  let singleLeg = gateway.systemoneEnabledCount() == 1
  let promptKib = request.body.len div 1024

  let order = gateway.systemoneOrder(epochTime())
  if order.len == 0:
    # DEC-26. Same honest answer as the chat door: no leg is dialled, so the code
    # is 503 and the body says how long to wait. Nothing here names a leg.
    let summary = gateway.systemoneCoolingSummary(epochTime())
    route = ""
    status = 503
    answered = true
    if summary.enabled == 0:
      terminalReason = "no_leg_enabled"
      legsCooling = 0
      await request.sendErrorBody(503, noLegEnabledBody())
    else:
      terminalReason = "all_legs_cooling"
      legsCooling = summary.cooling
      retryAfterS = max(summary.retryAfterS, 1)
      await request.sendErrorBodyWithHeaders(503,
        allLegsCoolingBody(retryAfterS), @[("Retry-After", $retryAfterS)])

  if not answered and request.body.strip().len == 0:
    route = gateway.cfg.systemone[0].name
    await request.sendErrorBody(400,
      "{\"error\":{\"type\":\"bad_request\",\"message\":\"body\"}}")
    status = 400
    answered = true

  if not answered:
    for position, index in order:
      let leg = gateway.cfg.systemone[index]
      route = leg.name
      gateway.systemone[index].attempted = true
      servedModel = leg.model
      # Same rule as the chat door: the leg is handed the caller's request itself
      # when its configured model id is already the one in the body, and only a
      # real edit allocates.
      let legRequest =
        if leg.model == requestModel(request.body): request
        else: request.withBody(rewriteModel(request.body, leg.model))
      let outcome = await gateway.attemptSystemone(legRequest, leg, totalDeadline)
      if outcome.kind == akFailed:
        gateway.startSystemoneCooldown(index, outcome.reason,
                                       outcome.headerWindowMs, singleLeg,
                                       outcome.retryAfterS)
        if firstReason.len == 0:
          firstReason = outcome.reason
          firstFrom = leg.name
        if outcome.reason == TokenRateLimited and outcome.passthroughBody.len > 0:
          lastRateBody = outcome.passthroughBody
          lastRateStatus = outcome.status
          lastRateS = outcome.retryAfterS
        if position + 1 < order.len:
          gateway.recordEvent(leg.name,
                              gateway.cfg.systemone[order[position + 1]].name,
                              outcome.reason)
        continue
      status = outcome.status
      terminalAbort = outcome.kind == akAborted
      if terminalAbort:
        abortReason = outcome.reason
      tokensIn = outcome.tokensIn
      tokensOut = outcome.tokensOut
      if outcome.headerMs >= 0:
        headerMs = outcome.headerMs
      if outcome.kind != akTerminal:
        gateway.markSystemoneServed(index)
      answered = true
      break

  if not answered and lastRateBody.len > 0:
    var extra: seq[(string, string)]
    if lastRateS >= 0:
      extra.add ("Retry-After", $lastRateS)
    await request.sendErrorBodyWithHeaders(lastRateStatus, lastRateBody, extra)
    status = lastRateStatus
    retryAfterS = lastRateS
    terminalReason = TokenRateLimited
    tokensIn = none(int)
    tokensOut = none(int)
    answered = true

  if not answered:
    let message = if firstReason.len > 0: firstReason else: "all_legs_failed"
    await request.sendErrorBody(502, allLegsFailedBody(message))
    status = 502
    tokensIn = none(int)
    tokensOut = none(int)

  # The same completion the chat door uses, so this door's decisions land in the
  # same log and the same counters. No alias and no effort apply here, and
  # `stream` is always false: System One answers once.
  gateway.requests.inc
  if tokensIn.isSome:
    gateway.tokensInTotal += tokensIn.get
  if tokensOut.isSome:
    gateway.tokensOutTotal += tokensOut.get

  let logReason =
    if terminalAbort and abortReason.len > 0: abortReason
    elif terminalAbort: TokenMidStreamAbort
    elif terminalReason.len > 0: terminalReason
    else: firstReason

  let latencyMs = int((epochTime() - started) * 1000.0)
  let costUsd =
    if gateway.cfg.prices.len == 0: none(float)
    else: requestCost(gateway.cfg, servedModel, tokensIn, tokensOut)
  gateway.metrics.recordMetrics(route, status, latencyMs, logReason)
  if costUsd.isSome:
    gateway.costUsdTotal += costUsd.get
    inc gateway.costUsdKnown
  gateway.recordRequestLog(requestLogLine(
      ts = nowStamp(),
      route = route,
      status = status,
      latencyMs = latencyMs,
      tokensIn = tokensIn,
      tokensOut = tokensOut,
      failoverFrom = firstFrom,
      failoverReason = logReason,
      stream = false,
      costUsd = costUsd,
      promptKib = promptKib,
      headerMs = headerMs,
      legsCooling = legsCooling,
      retryAfterS = retryAfterS))
