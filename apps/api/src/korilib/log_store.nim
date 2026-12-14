# Append-only request log writer, size-based rotation, and bounded tail reader.

import std/[json, options, os, posix, strutils, times]

import ./types
import ./json_util

var logFdToClose*: cint = -1

# ---------------------------------------------------------------- log writer ---

proc requestLogLine*(ts, route: string, status, latencyMs: int,
                     tokensIn, tokensOut: Option[int],
                     failoverFrom, failoverReason: string,
                     stream: bool, alias = "", effortClamped = "",
                     costUsd = none(float), promptKib = -1, headerMs = -1,
                     legsCooling = -1, retryAfterS = -1): string =
  ## The nine keys of SPEC §5.1 in that order, plus `alias` as a tenth when the
  ## caller named a gateway alias, plus `effort_clamped` as an eleventh when the
  ## leg's ceiling pulled the requested effort down, plus `cost_usd` as a twelfth
  ## when the config prices the model that served. All three extra keys are
  ## conditional and come last: a request that named no alias, never clamped and
  ## ran on an unpriced model carries exactly the nine. Redaction is structural
  ## (R17): no header, no body and no credential is a parameter here, so there is
  ## nothing for a later pass to strip. "no alias" and "an empty alias" are
  ## different facts, and only the first one reaches this proc; the same holds for
  ## a clamp that never happened and for a model the config does not price.
  result = "{\"ts\":" & jsonEscape(ts) &
    ",\"route\":" & jsonEscape(route) &
    ",\"status\":" & $status &
    ",\"latency_ms\":" & $latencyMs &
    ",\"tokens_in\":" & jsonIntOrNull(tokensIn) &
    ",\"tokens_out\":" & jsonIntOrNull(tokensOut) &
    ",\"failover_from\":" & jsonEscape(failoverFrom) &
    ",\"failover_reason\":" & jsonEscape(failoverReason) &
    ",\"stream\":" & (if stream: "true" else: "false")
  if alias.len > 0:
    result.add ",\"alias\":" & jsonEscape(alias)
  if effortClamped.len > 0:
    result.add ",\"effort_clamped\":" & jsonEscape(effortClamped)
  if costUsd.isSome:
    result.add ",\"cost_usd\":" & jsonUsd6(costUsd.get)
  # DEC-26. Four more optional keys, last for the same reason as the three above:
  # a line written by an older binary still parses, and a reader that knows only
  # the nine keys sees the same row it always did.
  if promptKib >= 0:
    result.add ",\"prompt_kib\":" & $promptKib
  if headerMs >= 0:
    result.add ",\"header_ms\":" & $headerMs
  if legsCooling >= 0:
    result.add ",\"legs_cooling\":" & $legsCooling
  if retryAfterS >= 0:
    result.add ",\"retry_after_s\":" & $retryAfterS
  result.add "}"

proc openRequestLog*(path: string, rotateBytes: int64 = 0,
                     keep = DefaultLogKeep): RequestLog =
  ## Opened once, for the process lifetime: O_WRONLY|O_CREAT|O_APPEND, mode 0640.
  let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_APPEND,
                      Mode(LogFileMode))
  if fd < 0:
    raise newException(ConfigError,
      "cannot open log '" & path & "': errno " & $errno)
  result.fd = fd
  result.path = path
  result.rotateBytes = rotateBytes
  result.keep = keep
  try:
    result.bytes = getFileSize(path)
  except CatchableError:
    result.bytes = 0
  logFdToClose = fd

proc rotateLog*(log: var RequestLog): bool =
  ## Close, shift `<path>.<n>` one place up, move the live file to `.1`, reopen.
  ## A failed shift is reported and the old fd is kept, so a rotation that could
  ## not happen loses no request line; the file simply keeps growing.
  let path = log.path
  discard posix.close(log.fd)
  logFdToClose = -1
  try:
    # Oldest first, so the file about to be overwritten is gone before any move.
    let oldest = path & "." & $log.keep
    if fileExists(oldest):
      removeFile(oldest)
    var index = log.keep - 1
    while index >= 1:
      let source = path & "." & $index
      if fileExists(source):
        moveFile(source, path & "." & $(index + 1))
      dec index
    if fileExists(path):
      moveFile(path, path & ".1")
  except CatchableError as error:
    stderr.writeLine("kori: log rotation failed: " & error.msg &
                     " (continuing in the current file)")
    let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_APPEND,
                        Mode(LogFileMode))
    if fd >= 0:
      log.fd = fd
      logFdToClose = fd
    else:
      # The fd this proc closed is still in `log.fd`. Keeping that number is a
      # real hazard: the kernel hands it to the next open, and the log would then
      # write request lines into whatever that turns out to be. -1 makes
      # appendLine reopen by path instead.
      log.fd = -1
    return false
  let fd = posix.open(path.cstring, O_WRONLY or O_CREAT or O_APPEND,
                      Mode(LogFileMode))
  if fd < 0:
    stderr.writeLine("kori: cannot reopen log after rotation: errno " & $errno)
    log.fd = -1
    return false
  log.fd = fd
  logFdToClose = fd
  log.bytes = 0
  log.justRotated = true
  true

proc reopenLog(log: var RequestLog): bool =
  ## After a rotation that could not reopen the file, the fd is -1. Writing to it
  ## fails on every request, so each append retries the open once: the disk may
  ## have room again, or the mount may be back.
  let fd = posix.open(log.path.cstring, O_WRONLY or O_CREAT or O_APPEND,
                      Mode(LogFileMode))
  if fd < 0:
    return false
  log.fd = fd
  logFdToClose = fd
  # The byte counter follows the file this process is now writing to, not the one
  # it lost, or the next rotation would fire at the wrong size.
  try:
    log.bytes = getFileSize(log.path)
  except CatchableError:
    log.bytes = 0
  true

proc reportLogFailure(log: var RequestLog, detail: string) =
  ## The request path is the hot path: report the first failed append of an
  ## outage and the first one that succeeds after it, never one line per request.
  if not log.failing:
    log.failing = true
    stderr.writeLine("kori: request log is not being written: " & detail)

proc appendLine*(log: var RequestLog, line: string): bool =
  ## One write(2) carrying the whole line including its newline (CONTRACT §3). A
  ## short write is left short rather than spliced: a partial line is honest, two
  ## interleaved requests are not. Returns false whenever the line did not reach
  ## the file, so the caller can tally it; the line it writes to stderr is one
  ## per outage, not one per request.
  let data = line & "\n"
  log.justRotated = false
  # Rotation is checked against the size this process has accounted for, so a
  # request never has to stat the file. The check runs before the write, so a
  # rotation never splits a line.
  if log.rotateBytes > 0 and log.bytes > 0 and
     log.bytes + int64(data.len) > log.rotateBytes:
    if log.rotateLog():
      log.bytes = 0
  if log.fd < 0 and not reopenLog(log):
    log.reportLogFailure("no open file for '" & log.path & "': errno " & $errno)
    return false
  var written = posix.write(log.fd, unsafeAddr data[0], data.len)
  if written < 0 and errno == EINTR:
    written = posix.write(log.fd, unsafeAddr data[0], data.len)
  if written != data.len:
    let detail = if written < 0: "errno " & $errno
                 else: "short write: " & $written & " of " & $data.len & " bytes"
    log.reportLogFailure(detail & " to '" & log.path & "'")
    return false
  if log.failing:
    log.failing = false
    stderr.writeLine("kori: request log is being written again: '" &
                     log.path & "'")
  log.bytes += int64(written)
  true

proc recordRequestLog*(gateway: Gateway, line: string) =
  ## Both request paths reach the file through here, so the answer to "did this
  ## line land" is tallied in one place. A lost line is the whole risk of this
  ## design: the gateway keeps serving, so only a counter can make it visible.
  if not gateway.log.appendLine(line):
    inc gateway.metrics.logWriteFailures
    return
  # After a rotation the live file starts at zero, so the total the page reports
  # is the one for the file it is actually reading.
  if gateway.log.justRotated:
    gateway.logLines = 1
  else:
    inc gateway.logLines

# ---------------------------------------------------------------- log tail ---

proc countLines*(path: string): int =
  ## The total line count is read once, at startup, so a page never has to walk
  ## the whole file to answer `file.lines`. Appends keep it in step afterwards.
  var file: File
  if not open(file, path, fmRead):
    return 0
  defer: file.close()
  var buffer = newString(65536)
  var lastByte = '\n'
  while true:
    let got = readBuffer(file, addr buffer[0], buffer.len)
    if got <= 0:
      break
    for index in 0 ..< got:
      if buffer[index] == '\n':
        inc result
    lastByte = buffer[got - 1]
  if lastByte != '\n':
    inc result

proc parseRfc3339*(value: string): Option[float] =
  ## Tolerant on fractional seconds only, because two producers write this log.
  var text = value.strip()
  let dot = text.find('.')
  if dot >= 0:
    var index = dot + 1
    while index < text.len and text[index] in {'0' .. '9'}:
      inc index
    text = text[0 ..< dot] & text[index .. ^1]
  try:
    result = some(parse(text, "yyyy-MM-dd'T'HH:mm:sszzz").toTime().toUnix().float)
  except CatchableError:
    result = none(float)

proc buildLogRow*(node: JsonNode): JsonNode =
  ## Exactly the twelve keys of SPEC §5.1, in that order. `alias`,
  ## `effort_clamped` and `cost_usd` are conditional and come last: they are there
  ## only when the line carries them. Anything else a line carries is dropped, so
  ## the page cannot widen the row by accident.
  result = newJObject()
  for key in LogRowKeys:
    let value = node{key}
    if value == nil:
      # `alias`, `effort_clamped` and `cost_usd` are the three keys a line may
      # legitimately lack; every other key is written on every line, so a null
      # there means the line itself is damaged.
      if key in OptionalLogKeys:
        continue
      result[key] = newJNull()
    else:
      result[key] = value

proc rowMatches*(node: JsonNode, filter: LogFilter): bool =
  if filter.hasRoute:
    let route = node{"route"}
    if route == nil or route.kind != JString or route.getStr() != filter.route:
      return false
  if filter.hasAlias:
    # The exact string the caller sent, prefix included. A row without the key
    # never matches: it answered a provider id, not an alias.
    let alias = node{"alias"}
    if alias == nil or alias.kind != JString or alias.getStr() != filter.alias:
      return false
  if filter.statusClass != 0:
    let status = node{"status"}
    if status == nil or status.kind != JInt or
       status.getInt() div 100 != filter.statusClass:
      return false
  if filter.hasReason:
    let reason = node{"failover_reason"}
    let text = if reason != nil and reason.kind == JString: reason.getStr() else: ""
    if text != filter.reason:
      return false
  if filter.stream >= 0:
    let stream = node{"stream"}
    let value = stream != nil and stream.kind == JBool and stream.getBool()
    if value != (filter.stream == 1):
      return false
  if filter.hasSince:
    let stamp = node{"ts"}
    if stamp == nil or stamp.kind != JString:
      return false
    let moment = parseRfc3339(stamp.getStr())
    if moment.isNone or moment.get < filter.sinceEpoch:
      return false
  true

proc readLogTail*(path: string, totalLines: int, offset, limit: int,
                  filter: LogFilter): TailPage =
  ## Scans backward from EOF, one block at a time, and stops once the page plus
  ## one proving line is in hand, the 5,000-line budget is spent, or the start of
  ## the file is reached. The whole file is never loaded.
  result.exists = fileExists(path)
  result.lines = totalLines
  result.offset = offset
  result.limit = limit
  result.reachedBeginning = true
  if not result.exists:
    return
  var file: File
  if not open(file, path, fmRead):
    result.exists = false
    return
  defer: file.close()
  let size = getFileSize(file)
  result.bytes = size
  # A page never needs more lines than the scan budget can hold, and clamping
  # keeps a huge `offset` from overflowing the target below.
  var wanted = offset + limit + 1
  if wanted < 0 or wanted > LogScanBudget + 1:
    wanted = LogScanBudget + 1
  var pos = size
  var buf = ""
  var processed = 0
  var scanned = 0
  var matched = 0
  var done = false
  result.reachedBeginning = false
  while not done and pos > 0:
    let count = int(min(int64(LogTailBlock), pos))
    let newPos = pos - count
    var chunk = newString(count)
    setFilePos(file, newPos)
    let got = readBuffer(file, addr chunk[0], count)
    if got <= 0:
      break
    if got < count:
      chunk.setLen(got)
    buf = chunk & buf
    pos = newPos
    var atLineStart = pos == 0
    if not atLineStart:
      var previous: char
      setFilePos(file, pos - 1)
      if readBuffer(file, addr previous, 1) == 1 and previous == '\n':
        atLineStart = true
    var parts = buf.split('\n')
    if buf.len > 0 and buf[^1] == '\n':
      parts.setLen(parts.len - 1)
    let firstComplete = if atLineStart: 0 else: 1
    let complete = parts.len - firstComplete
    var index = parts.len - processed - 1
    while index >= firstComplete:
      let line = parts[index]
      inc scanned
      if line.len > 0:
        var node: JsonNode
        var parsed = true
        try:
          node = parseJson(line)
        except CatchableError:
          parsed = false
        if parsed and node.kind == JObject and rowMatches(node, filter):
          inc matched
          if matched > offset and matched <= offset + limit:
            result.rows.add(buildLogRow(node))
      if matched >= wanted:
        done = true
        break
      if scanned >= LogScanBudget:
        done = true
        result.budgetExhausted = true
        break
      dec index
    processed = complete
  result.linesScanned = scanned
  # `done` means the scan stopped on its own terms (page full or budget spent),
  # so older lines remain behind the oldest one examined. A scan that ran out of
  # file instead reached the beginning and there is nothing older.
  result.reachedBeginning = not done
  result.moreOlder = done
  if result.rows.len > 0:
    let stamp = result.rows[^1]{"ts"}
    if stamp != nil and stamp.kind == JString:
      result.oldestReadAt = stamp.getStr()
