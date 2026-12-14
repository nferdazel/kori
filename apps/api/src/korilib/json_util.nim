# JSON string utilities, textual JSON patching, request inspection, and usage parsing.

import std/[algorithm, json, options, strutils]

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
  formatFloat(value, ffDecimal, 6)

proc jsonFloat6*(value: float): JsonNode =
  ## The same six-decimal number as `jsonUsd6`, as a JSON number rather than a
  ## string, so a dashboard can sum it without parsing text.
  parseJson(formatFloat(value, ffDecimal, 6))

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

proc chatFacts*(body: string): ChatFacts =
  ## A body that does not parse, or whose root is not an object, reads as "the
  ## caller named nothing": same answer the three per-field parses gave.
  try:
    let node = parseJson(body)
    if node.kind == JObject:
      let model = node{"model"}
      if model != nil and model.kind == JString:
        result.model = model.getStr()
      let effort = node{"reasoning_effort"}
      if effort != nil and effort.kind == JString:
        result.effort = effort.getStr()
      let stream = node{"stream"}
      if stream != nil and stream.kind == JBool:
        result.stream = stream.getBool()
  except CatchableError:
    discard

proc needsIncludeUsage*(body: string): bool =
  ## R10: the key is added only when the caller sent none and there is an object to
  ## add it to. Asked first, so a request that already carries it is never copied.
  not body.contains("\"stream_options\"") and body.find('{') >= 0

proc injectIncludeUsage*(body: string): string =
  ## R10: kori sets `stream_options.include_usage` when the caller did not. The
  ## edit is textual and touches nothing else, so the rest of the caller's bytes
  ## reach the leg unchanged (A6b compares the parsed request minus that key).
  if body.contains("\"stream_options\""):
    return body
  let brace = body.find('{')
  if brace < 0:
    return body
  let after = skipJsonWs(body, brace + 1)
  let addition = "\"stream_options\":{\"include_usage\":true}"
  if after < body.len and body[after] == '}':
    body[0 .. brace] & addition & body[after .. ^1]
  else:
    body[0 .. brace] & addition & "," & body[after .. ^1]

proc isKeyNamed(rawKey, name: string): bool =
  ## A top-level key as it appears in the caller's bytes, matched after unescaping:
  ## `"model"` and `"mo\u0064el"` are the same key, and a rewrite has to catch both.
  if rawKey == name:
    return true
  if rawKey.contains('\\'):
    try:
      let parsed = parseJson("\"" & rawKey & "\"")
      if parsed.kind == JString and parsed.getStr() == name:
        return true
    except CatchableError:
      discard
  false

proc rewriteTopLevelString*(body, key, value: string): string =
  ## The top-level string `key` becomes `value`, at the top level and nowhere
  ## else. Textual on purpose: every other byte the caller sent still reaches the
  ## leg, the same promise `injectIncludeUsage` keeps. A body with no such key, or
  ## with a non-string value there, is returned untouched, never refused.
  if key.len == 0 or body.len == 0:
    return body

  var stack: seq[char] = @[]
  var expectingKey = false
  var replacements: seq[tuple[valStart, valStop: int]] = @[]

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
        let rawKey = body[strStart + 1 ..< strStop]
        expectingKey = false
        var cursor = skipJsonWs(body, i)
        if cursor < body.len and body[cursor] == ':':
          cursor = skipJsonWs(body, cursor + 1)
          if isKeyNamed(rawKey, key) and cursor < body.len and body[cursor] == '"':
            let vEnd = stringLiteralEnd(body, cursor)
            if vEnd < 0:
              return body
            let vStop = vEnd + 1
            replacements.add((cursor, vStop))
            i = vStop
          else:
            i = cursor
    else:
      inc i

  if replacements.len == 0:
    return body

  let replacement = $(%value)
  var res = ""
  var lastIdx = 0
  for r in replacements:
    res.add body[lastIdx ..< r.valStart]
    res.add replacement
    lastIdx = r.valStop
  if lastIdx < body.len:
    res.add body[lastIdx .. ^1]
  res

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

proc scanStreamUsage*(slice: string, tokensIn, tokensOut: var Option[int]) =
  ## The final usage chunk is the only place a stream reports tokens (R10).
  for line in slice.splitLines():
    if not line.startsWith("data: "):
      continue
    let payload = line[6 .. ^1].strip()
    if payload.len == 0 or payload == "[DONE]":
      continue
    let (ins, outs) = usageTokens(payload)
    if ins.isSome:
      tokensIn = ins
    if outs.isSome:
      tokensOut = outs

proc systemoneUsage*(body: string): (Option[int], Option[int]) =
  ## DEC-19. System One reports `usage.input_tokens` and `usage.output_tokens`,
  ## not the [OI] `prompt_tokens`/`completion_tokens`, so the chat reader finds
  ## nothing here. Provider-reported only: a leg that reports nothing gets null.
  extractUsagePair(body, "input_tokens", "output_tokens")
