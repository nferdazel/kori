# JSON string utilities, textual JSON patching, request inspection, and usage parsing.

import std/[algorithm, json, math, options, strutils, unicode]

import ./types

proc jsonEscape*(value: string): string =
  result = newStringOfCap(value.len + 2)
  result.add '"'
  for ch in value:
    case ch
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    else:
      if ord(ch) < 0x20:
        result.add "\\u" & toHex(ord(ch), 4).toLowerAscii()
      else:
        result.add ch
  result.add '"'

proc jsonIntOrNull*(value: Option[int]): string =
  if value.isSome: $value.get else: "null"

proc jsonUsd6*(value: float): string =
  ## Six decimals of a dollar is a tenth of a cent: below that a log line is
  ## noise, not money. Fixed form so two lines for the same request differ only
  ## when the numbers do.
  if classify(value) in {fcNan, fcInf, fcNegInf}:
    return "0.000000"
  formatFloat(value, ffDecimal, 6)

proc jsonFloat6*(value: float): JsonNode =
  ## The same six-decimal number as `jsonUsd6`, as a JSON number rather than a
  ## string, so a dashboard can sum it without parsing text. Non-finite inputs
  ## return 0.0 without touching `parseJson`.
  if classify(value) in {fcNan, fcInf, fcNegInf}:
    return newJFloat(0.0)
  let rounded =
    if abs(value) >= 1e15: value
    else: round(value * 1_000_000.0) / 1_000_000.0
  if classify(rounded) in {fcNan, fcInf, fcNegInf} or rounded == 0.0:
    return newJFloat(0.0)
  newJFloat(rounded)

proc cutUtf8*(value: string, limit: int): string =
  ## A byte cut can land inside a multi-byte rune, and jsonEscape passes every
  ## byte >= 0x20 through raw, so half a rune would make the log line invalid
  ## UTF-8. Back off to the start of that rune instead. A rune longer than the
  ## limit cannot happen in UTF-8 (four bytes at most), but the loop still ends
  ## at 0 and yields the empty string rather than reading out of bounds.
  if limit <= 0: return ""
  if limit >= value.len: return value
  var stop = limit
  while stop > 0 and (ord(value[stop]) and 0b1100_0000) == 0b1000_0000:
    dec stop
  result = value[0 ..< stop]

proc redactUrl*(value: string): string =
  ## §5.4: a `base_url` that carries a credential prints neither the credential
  ## nor the host beside it; the answer is `scheme://<redacted>` when it carries
  ## one. Any `@` anywhere in the value counts: inside the authority it is
  ## userinfo, and outside it may be a password that a `/`, `?` or `#` pushed out
  ## of the authority (`user:pa/ss@host`, `user:pw#x@token`) or a userinfo-style
  ## tail after a path (`host/user:pw@h2`). Six shape rules were tried across
  ## F1c, F1f, F1g, F1h, F1i and F1j and each one was wrong in a new shape,
  ## because a credential is itself shaped like a host (a JWT, `sk.live.…`, any
  ## `vendor.env.key`). The `@` alone is the tell; a value without one cannot
  ## carry userinfo. The host is never salvaged. Cost, declared: a clean URL with
  ## a literal `@` in its path or query also redacts. Dialing is unaffected:
  ## `parseUri` still reads the configured value; only this print is decided.
  let schemeAt = value.find("://")
  let authStart =
    if schemeAt >= 0: schemeAt + 3
    elif value.startsWith("//"): 2
    else: 0
  # F1c closed 2026-11-26: one rule instead of a shape heuristic. Over-redaction
  # is the safe direction, and the alternative printed a credential six times.
  if value.contains('@'):
    return value[0 ..< authStart] & "<redacted>"
  let query = value.find('?')
  if query >= 0:
    let tail = value[query + 1 .. ^1].toLowerAscii()
    if tail.contains("key") or tail.contains("token") or tail.contains("secret") or
       tail.contains("api"):
      return value[0 ..< query]
  let fragment = value.find('#')
  if fragment >= 0 and (query < 0 or fragment < query):
    return value[0 ..< fragment]
  value

# --------------------------------------------------------- JSON span scanner ---

proc skipJsonWs(raw: string, start: int): int =
  result = start
  while result < raw.len and raw[result] in {' ', '\t', '\r', '\n'}:
    inc result

proc stringLiteralEnd*(raw: string, quoteAt: int): int =
  ## Index of the closing quote of the string opening at `quoteAt`, or -1.
  var index = quoteAt + 1
  while index < raw.len:
    case raw[index]
    of '\\': index += 2
    of '"': return index
    else: inc index
  -1

proc jsonValueEnd*(raw: string, start: int): int =
  ## The last byte of the JSON value beginning at `start`, or -1. String-aware, so
  ## a brace inside a token or a URL cannot end an object early.
  if start < 0 or start >= raw.len:
    return -1
  case raw[start]
  of '{', '[':
    var depth = 0
    var i = start
    while i < raw.len:
      case raw[i]
      of '"':
        let stop = stringLiteralEnd(raw, i)
        if stop < 0:
          return -1
        i = stop + 1
        continue
      of '{', '[': inc depth
      of '}', ']':
        dec depth
        if depth == 0:
          return i
      else: discard
      inc i
    -1
  of '"':
    stringLiteralEnd(raw, start)
  else:
    var i = start
    while i < raw.len and raw[i] notin {',', '}', ']', ' ', '\t', '\r', '\n'}:
      inc i
    i - 1

proc enclosingObject*(raw: string, pos: int): tuple[found: bool, open, close: int] =
  ## The innermost JSON object containing byte `pos`, found by a string-aware
  ## brace walk so a brace inside a token or a URL cannot fool it.
  var stack: seq[int]
  var index = 0
  while index < raw.len:
    case raw[index]
    of '"':
      let stop = stringLiteralEnd(raw, index)
      if stop < 0:
        return (false, 0, 0)
      if pos >= index and pos <= stop:
        if stack.len == 0:
          return (false, 0, 0)
        let close = jsonValueEnd(raw, stack[^1])
        return if close >= 0: (true, stack[^1], close) else: (false, 0, 0)
      index = stop + 1
      continue
    of '{': stack.add index
    of '}':
      if stack.len > 0: discard stack.pop()
    else: discard
    if index == pos:
      if stack.len == 0:
        return (false, 0, 0)
      let close = jsonValueEnd(raw, stack[^1])
      return if close >= 0: (true, stack[^1], close) else: (false, 0, 0)
    inc index
  (false, 0, 0)

proc oauthBlockSpan*(raw: string,
                     tokenUrl: string): tuple[found: bool, open, close: int] =
  ## The byte span of the `oauth` object whose `token_url` is this leg's. Located
  ## by that value rather than by a line number, so reformatting the file is safe.
  ## Two legs sharing one token endpoint are ambiguous and are not guessed at.
  const needle = "\"token_url\""
  let expected = jsonEscape(tokenUrl)
  var hits: seq[int]
  var searchAt = 0
  while true:
    let at = raw.find(needle, searchAt)
    if at < 0:
      break
    searchAt = at + needle.len
    var cursor = skipJsonWs(raw, searchAt)
    if cursor >= raw.len or raw[cursor] != ':':
      continue
    cursor = skipJsonWs(raw, cursor + 1)
    if cursor >= raw.len or raw[cursor] != '"':
      continue
    let stop = stringLiteralEnd(raw, cursor)
    if stop < 0:
      continue
    if raw[cursor .. stop] == expected:
      hits.add at
  if hits.len != 1:
    return (false, 0, 0)
  enclosingObject(raw, hits[0])

proc lineIndent*(raw: string, pos: int): string =
  ## The leading whitespace of the line `pos` sits on, so a spliced block keeps
  ## the file's own indentation instead of collapsing it onto one line.
  var start = pos
  while start > 0 and raw[start - 1] != '\n': dec start
  var stop = start
  while stop < raw.len and raw[stop] in {' ', '\t'}: inc stop
  raw[start ..< stop]

proc oauthBlockText*(leg: Leg, state: OauthState, indent: string): string =
  ## The oauth object as it is written back: same keys, same order, live values,
  ## one key per line at the file's own indentation. Everything outside this one
  ## object keeps its bytes.
  var keys: seq[(string, string)]
  keys.add(("\"token_url\"", jsonEscape(leg.oauth.tokenUrl)))
  keys.add(("\"client_id\"", jsonEscape(leg.oauth.clientId)))
  if leg.oauth.clientSecret.len > 0:
    keys.add(("\"client_secret\"", jsonEscape(leg.oauth.clientSecret)))
  keys.add(("\"refresh_token\"", jsonEscape(state.refreshToken)))
  if state.accessToken.len > 0:
    keys.add(("\"access_token\"", jsonEscape(state.accessToken)))
  if state.expiresAt > 0:
    keys.add(("\"expires_at\"", $int64(state.expiresAt)))
  if leg.oauth.refreshSkewSeconds != DefaultRefreshSkewS:
    keys.add(("\"refresh_skew_seconds\"", $leg.oauth.refreshSkewSeconds))
  result = "{\n"
  for index, (name, value) in keys:
    result.add indent & "  " & name & ": " & value
    if index + 1 < keys.len:
      result.add ","
    result.add "\n"
  result.add indent & "}"

proc overridesSpan*(raw: string): JsonSpan =
  ## The top-level `"overrides"` value. Only a key at depth 1 can match, so an
  ## `overrides` string inside a leg or a header value is never touched.
  var depth = 0
  var i = 0
  while i < raw.len:
    case raw[i]
    of '"':
      let endQuote = stringLiteralEnd(raw, i)
      if endQuote < 0:
        return
      var j = skipJsonWs(raw, endQuote + 1)
      if depth == 1 and j < raw.len and raw[j] == ':' and
         raw[i + 1 ..< endQuote] == "overrides":
        j = skipJsonWs(raw, j + 1)
        if j >= raw.len:
          return
        let endValue = jsonValueEnd(raw, j)
        if endValue >= j:
          return JsonSpan(found: true, valueStart: j, valueEnd: endValue)
      i = endQuote + 1
    of '{':
      inc depth
      inc i
    of '}':
      dec depth
      inc i
    else:
      inc i

proc overrideMapText*(pairs: seq[(string, bool)]): string =
  ## Sorted by name so two writes of the same state produce the same bytes.
  var parts: seq[string]
  for pair in pairs:
    parts.add jsonEscape(pair[0]) & ":" & (if pair[1]: "true" else: "false")
  parts.sort()
  "{" & parts.join(",") & "}"

proc patchOverridesText*(raw, valueText: string): string =
  let span = overridesSpan(raw)
  if span.found:
    return raw[0 ..< span.valueStart] & valueText & raw[span.valueEnd + 1 .. ^1]
  let close = raw.rfind('}')
  if close < 0:
    return ""
  let head = raw[0 ..< close]
  let needsComma = head.strip().len > 1
  head & (if needsComma: "," else: "") & "\n  \"overrides\": " & valueText &
    "\n" & raw[close .. ^1]

# ------------------------------------------------------------- request body ---

const
  MaxJsonDepth* = 256
  MaxSseCarryBytes* = 131_072

type
  SkipExpect = enum
    seVal, seValOrEnd, seKey, seKeyOrEnd, seColon, seCommaOrEnd

proc hexVal(ch: char): int {.inline.} =
  if ch in {'0'..'9'}: ord(ch) - ord('0')
  elif ch in {'a'..'f'}: ord(ch) - ord('a') + 10
  elif ch in {'A'..'F'}: ord(ch) - ord('A') + 10
  else: -1

proc parseHex4(raw: string, pos: int): int {.inline.} =
  if pos + 4 > raw.len:
    return -1
  var acc = 0
  for k in 0 ..< 4:
    let v = hexVal(raw[pos + k])
    if v < 0:
      return -1
    acc = (acc shl 4) or v
  acc

proc scanJsonString(raw: string, quoteAt: int): int =
  ## Strict RFC 8259 string scanner: returns index of closing quote or -1.
  var i = quoteAt + 1
  while i < raw.len:
    let ch = raw[i]
    if ch == '"':
      return i
    if ch == '\\':
      inc i
      if i >= raw.len:
        return -1
      case raw[i]
      of '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
        inc i
      of 'u':
        if parseHex4(raw, i + 1) < 0:
          return -1
        i += 5
      else:
        return -1
    elif ord(ch) < 0x20:
      return -1
    else:
      inc i
  -1

proc hasBackslash(raw: string, lo, hi: int): bool {.inline.} =
  for i in lo ..< hi:
    if raw[i] == '\\':
      return true
  false

proc decodeJsonString(raw: string, startQuote, endQuote: int): string =
  ## Unescapes a string already validated by `scanJsonString`.
  let lo = startQuote + 1
  if not hasBackslash(raw, lo, endQuote):
    return raw[lo ..< endQuote]
  result = newStringOfCap(endQuote - lo)
  var i = lo
  while i < endQuote:
    let ch = raw[i]
    if ch != '\\':
      result.add ch
      inc i
      continue
    inc i
    if i >= endQuote:
      break
    case raw[i]
    of '"': result.add '"'; inc i
    of '\\': result.add '\\'; inc i
    of '/': result.add '/'; inc i
    of 'b': result.add '\b'; inc i
    of 'f': result.add '\f'; inc i
    of 'n': result.add '\n'; inc i
    of 'r': result.add '\r'; inc i
    of 't': result.add '\t'; inc i
    of 'u':
      var cp = parseHex4(raw, i + 1)
      i += 5
      if cp >= 0xD800 and cp <= 0xDBFF and i + 6 <= endQuote and
         raw[i] == '\\' and raw[i + 1] == 'u':
        let low = parseHex4(raw, i + 2)
        if low >= 0xDC00 and low <= 0xDFFF:
          cp = 0x10000 + ((cp - 0xD800) shl 10) + (low - 0xDC00)
          i += 6
      if cp >= 0:
        result.add toUTF8(Rune(cp))
    else:
      inc i

proc skipJsonNumber(raw: string, start: int): int =
  var i = start
  if i < raw.len and raw[i] == '-':
    inc i
  if i >= raw.len:
    return -1
  if raw[i] == '0':
    inc i
  elif raw[i] in {'1'..'9'}:
    inc i
    while i < raw.len and raw[i] in {'0'..'9'}:
      inc i
  else:
    return -1
  if i < raw.len and raw[i] == '.':
    inc i
    if i >= raw.len or raw[i] notin {'0'..'9'}:
      return -1
    while i < raw.len and raw[i] in {'0'..'9'}:
      inc i
  if i < raw.len and raw[i] in {'e', 'E'}:
    inc i
    if i < raw.len and raw[i] in {'+', '-'}:
      inc i
    if i >= raw.len or raw[i] notin {'0'..'9'}:
      return -1
    while i < raw.len and raw[i] in {'0'..'9'}:
      inc i
  i

proc skipJsonValue(raw: string, start: int, baseDepth: int): int =
  ## Iterative zero-DOM JSON value skipper enforcing `MaxJsonDepth`.
  if start >= raw.len:
    return -1
  case raw[start]
  of '"':
    let stop = scanJsonString(raw, start)
    return if stop < 0: -1 else: stop + 1
  of 't':
    return if start + 4 <= raw.len and raw[start ..< start + 4] == "true":
      start + 4 else: -1
  of 'f':
    return if start + 5 <= raw.len and raw[start ..< start + 5] == "false":
      start + 5 else: -1
  of 'n':
    return if start + 4 <= raw.len and raw[start ..< start + 4] == "null":
      start + 4 else: -1
  of '-', '0'..'9':
    return skipJsonNumber(raw, start)
  of '{', '[':
    if baseDepth + 1 > MaxJsonDepth:
      return -1
    var stack: array[MaxJsonDepth, char]
    stack[0] = raw[start]
    var top = 1
    var expect = if raw[start] == '{': seKeyOrEnd else: seValOrEnd
    var i = start + 1
    while top > 0:
      i = skipJsonWs(raw, i)
      if i >= raw.len:
        return -1
      let ch = raw[i]
      case expect
      of seKeyOrEnd:
        if ch == '}':
          dec top
          inc i
          expect = seCommaOrEnd
        elif ch == '"':
          let stop = scanJsonString(raw, i)
          if stop < 0: return -1
          i = stop + 1
          expect = seColon
        else:
          return -1
      of seKey:
        if ch != '"': return -1
        let stop = scanJsonString(raw, i)
        if stop < 0: return -1
        i = stop + 1
        expect = seColon
      of seColon:
        if ch != ':': return -1
        inc i
        expect = seVal
      of seValOrEnd:
        if ch == ']':
          dec top
          inc i
          expect = seCommaOrEnd
        else:
          expect = seVal
          continue
      of seVal:
        case ch
        of '{', '[':
          if baseDepth + top + 1 > MaxJsonDepth:
            return -1
          stack[top] = ch
          inc top
          inc i
          expect = if ch == '{': seKeyOrEnd else: seValOrEnd
        of '"':
          let stop = scanJsonString(raw, i)
          if stop < 0: return -1
          i = stop + 1
          expect = seCommaOrEnd
        of 't':
          if i + 4 > raw.len or raw[i ..< i + 4] != "true": return -1
          i += 4
          expect = seCommaOrEnd
        of 'f':
          if i + 5 > raw.len or raw[i ..< i + 5] != "false": return -1
          i += 5
          expect = seCommaOrEnd
        of 'n':
          if i + 4 > raw.len or raw[i ..< i + 4] != "null": return -1
          i += 4
          expect = seCommaOrEnd
        of '-', '0'..'9':
          let stop = skipJsonNumber(raw, i)
          if stop < 0: return -1
          i = stop
          expect = seCommaOrEnd
        else:
          return -1
      of seCommaOrEnd:
        if ch == ',':
          inc i
          expect = if stack[top - 1] == '{': seKey else: seVal
        elif (ch == '}' and stack[top - 1] == '{') or
             (ch == ']' and stack[top - 1] == '['):
          dec top
          inc i
          expect = seCommaOrEnd
        else:
          return -1
    return i
  else:
    return -1

proc chatFacts*(body: string): ChatFacts =
  ## Single-pass zero-DOM depth-1 scanner. A body that does not parse, exceeds
  ## `MaxJsonDepth`, or whose root is not an object reads as empty `ChatFacts()`.
  var i = skipJsonWs(body, 0)
  if i >= body.len or body[i] != '{':
    return ChatFacts()
  i = skipJsonWs(body, i + 1)
  if i >= body.len:
    return ChatFacts()
  if body[i] == '}':
    i = skipJsonWs(body, i + 1)
    return if i == body.len: result else: ChatFacts()
  while true:
    if i >= body.len or body[i] != '"':
      return ChatFacts()
    let keyEnd = scanJsonString(body, i)
    if keyEnd < 0:
      return ChatFacts()
    # Longest tracked key is "reasoning_effort" (16 chars, <= 96 escaped bytes).
    let rawKeyLen = keyEnd - (i + 1)
    let key =
      if rawKeyLen <= 96: decodeJsonString(body, i, keyEnd)
      else: ""
    i = skipJsonWs(body, keyEnd + 1)
    if i >= body.len or body[i] != ':':
      return ChatFacts()
    i = skipJsonWs(body, i + 1)
    if i >= body.len:
      return ChatFacts()
    case key
    of "model":
      if body[i] == '"':
        let vEnd = scanJsonString(body, i)
        if vEnd < 0: return ChatFacts()
        result.model = decodeJsonString(body, i, vEnd)
        i = vEnd + 1
      else:
        result.model = ""
        i = skipJsonValue(body, i, 1)
        if i < 0: return ChatFacts()
    of "reasoning_effort":
      if body[i] == '"':
        let vEnd = scanJsonString(body, i)
        if vEnd < 0: return ChatFacts()
        result.effort = decodeJsonString(body, i, vEnd)
        i = vEnd + 1
      else:
        result.effort = ""
        i = skipJsonValue(body, i, 1)
        if i < 0: return ChatFacts()
    of "stream":
      if i + 4 <= body.len and body[i ..< i + 4] == "true" and
         (i + 4 == body.len or body[i + 4] in {' ', '\t', '\r', '\n', ',', '}'}):
        result.stream = true
        i += 4
      elif i + 5 <= body.len and body[i ..< i + 5] == "false" and
           (i + 5 == body.len or body[i + 5] in {' ', '\t', '\r', '\n', ',', '}'}):
        result.stream = false
        i += 5
      else:
        result.stream = false
        i = skipJsonValue(body, i, 1)
        if i < 0: return ChatFacts()
    of "stream_options":
      result.hasStreamOptions = true
      i = skipJsonValue(body, i, 1)
      if i < 0: return ChatFacts()
    else:
      i = skipJsonValue(body, i, 1)
      if i < 0: return ChatFacts()
    i = skipJsonWs(body, i)
    if i >= body.len:
      return ChatFacts()
    if body[i] == ',':
      i = skipJsonWs(body, i + 1)
      continue
    elif body[i] == '}':
      i = skipJsonWs(body, i + 1)
      return if i == body.len: result else: ChatFacts()
    else:
      return ChatFacts()

proc needsIncludeUsage*(body: string): bool =
  ## R10: the key is added only when the caller sent no top-level `stream_options`
  ## and the root is a JSON object.
  let start = skipJsonWs(body, 0)
  if start >= body.len or body[start] != '{':
    return false
  not chatFacts(body).hasStreamOptions

proc spliceIncludeUsage*(body: string): string =
  ## Inserts top-level `stream_options.include_usage` without re-scanning when the
  ## caller has already checked `chatFacts(body).hasStreamOptions`.
  let brace = skipJsonWs(body, 0)
  if brace >= body.len or body[brace] != '{':
    return body
  let after = skipJsonWs(body, brace + 1)
  const addition = "\"stream_options\":{\"include_usage\":true}"
  let needsComma = not (after < body.len and body[after] == '}')
  let outLen = brace + 1 + addition.len + (if needsComma: 1 else: 0) +
               (body.len - after)
  result = newStringOfCap(outLen)
  result.add body[0 .. brace]
  result.add addition
  if needsComma:
    result.add ','
  if after < body.len:
    let tailLen = body.len - after
    let oldLen = result.len
    result.setLen(oldLen + tailLen)
    copyMem(addr result[oldLen], unsafeAddr body[after], tailLen)

proc injectIncludeUsage*(body: string): string =
  ## R10: kori sets `stream_options.include_usage` when the caller did not. The
  ## edit is textual and touches nothing else, so the rest of the caller's bytes
  ## reach the leg unchanged (A6b compares the parsed request minus that key).
  if not needsIncludeUsage(body):
    return body
  spliceIncludeUsage(body)

proc isKeyNamed(body: string, startQuote, endQuote: int, name: string): bool =
  ## Matches a top-level JSON key against `name`, handling `\uXXXX` escapes without
  ## allocating a DOM tree.
  let lo = startQuote + 1
  let rawLen = endQuote - lo
  if not hasBackslash(body, lo, endQuote):
    if rawLen != name.len:
      return false
    for k in 0 ..< rawLen:
      if body[lo + k] != name[k]:
        return false
    return true
  if rawLen > name.len * 6:
    return false
  decodeJsonString(body, startQuote, endQuote) == name

proc appendSpan(dst: var string, src: string, lo, hi: int) {.inline.} =
  if hi <= lo:
    return
  let spanLen = hi - lo
  let oldLen = dst.len
  dst.setLen(oldLen + spanLen)
  copyMem(addr dst[oldLen], unsafeAddr src[lo], spanLen)

proc rewriteTopLevelStrings*(body: string,
                             updates: openArray[(string, string)]): string =
  ## Rewrites one or more top-level string keys in a single scan and a single
  ## output allocation, leaving every other byte untouched.
  if body.len == 0 or updates.len == 0:
    return body
  var hasActive = false
  for (k, _) in updates:
    if k.len > 0:
      hasActive = true
      break
  if not hasActive:
    return body

  var stack: seq[char] = @[]
  var expectingKey = false
  var replacements: seq[tuple[valStart, valStop, updateIdx: int]] = @[]

  var i = 0
  while i < body.len:
    case body[i]
    of '{':
      stack.add '{'
      if stack.len == 1:
        expectingKey = true
      inc i
    of '}':
      if stack.len > 0 and stack[^1] == '{':
        discard stack.pop()
      if stack.len == 1 and stack[0] == '{':
        expectingKey = false
      inc i
    of '[':
      stack.add '['
      inc i
    of ']':
      if stack.len > 0 and stack[^1] == '[':
        discard stack.pop()
      inc i
    of ',':
      if stack.len == 1 and stack[0] == '{':
        expectingKey = true
      inc i
    of '"':
      let isTopKey = (stack.len == 1 and stack[0] == '{' and expectingKey)
      let strStart = i
      let strStop = stringLiteralEnd(body, i)
      if strStop < 0:
        return body
      i = strStop + 1

      if isTopKey:
        expectingKey = false
        var cursor = skipJsonWs(body, i)
        if cursor < body.len and body[cursor] == ':':
          cursor = skipJsonWs(body, cursor + 1)
          var matchedIdx = -1
          for idx, (key, _) in updates:
            if key.len > 0 and isKeyNamed(body, strStart, strStop, key):
              matchedIdx = idx
              break
          if matchedIdx >= 0 and cursor < body.len and body[cursor] == '"':
            let vEnd = stringLiteralEnd(body, cursor)
            if vEnd < 0:
              return body
            let vStop = vEnd + 1
            replacements.add((cursor, vStop, matchedIdx))
            i = vStop
          else:
            i = cursor
    else:
      inc i

  if replacements.len == 0:
    return body

  var escaped = newSeq[string](updates.len)
  for idx, (_, val) in updates:
    escaped[idx] = jsonEscape(val)

  var outLen = body.len
  for r in replacements:
    outLen += escaped[r.updateIdx].len - (r.valStop - r.valStart)

  result = newStringOfCap(max(outLen, 0))
  var lastIdx = 0
  for r in replacements:
    result.appendSpan(body, lastIdx, r.valStart)
    result.add escaped[r.updateIdx]
    lastIdx = r.valStop
  result.appendSpan(body, lastIdx, body.len)

proc rewriteTopLevelString*(body, key, value: string): string =
  ## The top-level string `key` becomes `value`, at the top level and nowhere
  ## else. Textual on purpose: every other byte the caller sent still reaches the
  ## leg, the same promise `injectIncludeUsage` keeps. A body with no such key, or
  ## with a non-string value there, is returned untouched, never refused.
  if key.len == 0 or body.len == 0:
    return body
  rewriteTopLevelStrings(body, [(key, value)])

proc rewriteModel*(body, model: string): string =
  ## DEC-10: the leg's own model id replaces the caller's. One key, one rewrite,
  ## nothing else touched.
  if model.len == 0:
    return body
  rewriteTopLevelString(body, "model", model)

proc requestEffort*(body: string): string =
  ## The caller's top-level `reasoning_effort` string, or "" when the body has
  ## none. A parse, not a rewrite: nothing here has to keep the caller's bytes.
  chatFacts(body).effort

proc requestModel*(body: string): string =
  ## The caller's top-level `model` string, or "" when the body has none. A parse,
  ## not a rewrite: nothing here has to keep the caller's bytes.
  chatFacts(body).model

proc wantsStream*(body: string): bool =
  chatFacts(body).stream

# ---------------------------------------------------------------- usage read ---

proc extractUsagePair(body, inKey, outKey: string): (Option[int], Option[int]) =
  try:
    let node = parseJson(body)
    if node.kind == JObject:
      let usage = node{"usage"}
      if usage != nil and usage.kind == JObject:
        let tokensIn = usage{inKey}
        let tokensOut = usage{outKey}
        if tokensIn != nil and tokensIn.kind == JInt:
          result[0] = some(tokensIn.getInt())
        if tokensOut != nil and tokensOut.kind == JInt:
          result[1] = some(tokensOut.getInt())
  except CatchableError:
    discard

proc usageTokens*(body: string): (Option[int], Option[int]) =
  ## Provider-reported only. A provider that reports nothing gets null, never 0
  ## and never an estimate (R11).
  extractUsagePair(body, "prompt_tokens", "completion_tokens")

proc scanSseLine*(line: string, tokensIn, tokensOut: var Option[int],
                  sawDone: var bool) =
  ## Inspects one complete SSE line for `[DONE]` and final `usage` counts,
  ## skipping `parseJson` on delta chunks that carry no `"usage"` key.
  if not line.startsWith("data:"):
    return
  let payload = line[5 .. ^1].strip()
  if payload.len == 0:
    return
  if payload == "[DONE]":
    sawDone = true
    return
  if not payload.contains("\"usage\""):
    return
  let (ins, outs) = usageTokens(payload)
  if ins.isSome:
    tokensIn = ins
  if outs.isSome:
    tokensOut = outs

proc scanStreamUsage*(slice: string, tokensIn, tokensOut: var Option[int]) =
  ## The final usage chunk is the only place a stream reports tokens (R10).
  var ignoredDone = false
  for line in slice.splitLines():
    scanSseLine(line, tokensIn, tokensOut, ignoredDone)

proc feedSseUsage*(carry: var string, dropLine: var bool, chunk: string,
                   tokensIn, tokensOut: var Option[int], sawDone: var bool) =
  ## Line-buffers SSE chunks across TCP boundaries so usage JSON or `[DONE]`
  ## split across reads is still parsed, with carry bounded at 128 KiB.
  var start = 0
  while start < chunk.len:
    let nl = chunk.find('\n', start)
    if nl < 0:
      if not dropLine:
        let tailLen = chunk.len - start
        if carry.len + tailLen > MaxSseCarryBytes:
          carry.setLen(0)
          dropLine = true
        else:
          carry.appendSpan(chunk, start, chunk.len)
      return
    let segEnd = if nl > start and chunk[nl - 1] == '\r': nl - 1 else: nl
    if dropLine:
      dropLine = false
    elif carry.len > 0:
      let segLen = segEnd - start
      if carry.len + segLen <= MaxSseCarryBytes:
        var line = move carry
        carry = ""
        line.appendSpan(chunk, start, segEnd)
        if line.endsWith("\r"):
          line.setLen(line.len - 1)
        scanSseLine(line, tokensIn, tokensOut, sawDone)
      else:
        carry.setLen(0)
    elif segEnd > start:
      scanSseLine(chunk[start ..< segEnd], tokensIn, tokensOut, sawDone)
    start = nl + 1

proc flushSseUsage*(carry: var string, dropLine: var bool,
                    tokensIn, tokensOut: var Option[int], sawDone: var bool) =
  if not dropLine and carry.len > 0:
    var line = move carry
    carry = ""
    if line.endsWith("\r"):
      line.setLen(line.len - 1)
    scanSseLine(line, tokensIn, tokensOut, sawDone)
  else:
    carry.setLen(0)
    dropLine = false

proc systemoneUsage*(body: string): (Option[int], Option[int]) =
  ## DEC-19. System One reports `usage.input_tokens` and `usage.output_tokens`,
  ## not the [OI] `prompt_tokens`/`completion_tokens`, so the chat reader finds
  ## nothing here. Provider-reported only: a leg that reports nothing gets null.
  extractUsagePair(body, "input_tokens", "output_tokens")
