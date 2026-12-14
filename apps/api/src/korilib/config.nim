# CLI flag parsing, JSON config validation, credential reference scan, and atomic writes.

import std/[json, net, os, posix, strutils, tables, uri]

import ./types

# ---------------------------------------------------------------- CLI flags ---

proc usageLine*(): string =
  "usage: kori --config <path> [--address <ipv4-literal>] [--port <1-65535>] " &
  "[--log <path>] [--help]"

proc usageText*(): string =
  usageLine() & "\n\n" &
  "  --config   path to the JSON config file; required, no default\n" &
  "  --address  listener address; overrides listen.host, then " & DefaultHost & "\n" &
  "  --port     listener port; overrides listen.port, then " & $DefaultPort & "\n" &
  "  --log      request log path; overrides log.path, and one of the two is required\n" &
  "  --help     this text, on stdout, exit 0\n\n" &
  "Both '--flag value' and '--flag=value' are accepted. Precedence is\n" &
  "CLI > config > built-in default. Exit codes: 0 clean, 2 bad config or CLI,\n" &
  "1 anything else.\n"

proc failCli(msg: string) =
  raise newException(CliError, msg)

proc isIpLiteral*(value: string): bool =
  try:
    discard parseIpAddress(value)
    result = true
  except ValueError:
    result = false

proc parsePort*(value: string): int =
  try:
    result = parseInt(value.strip())
  except ValueError:
    failCli("--port is not an integer: '" & value & "'")
  if result < 1 or result > 65535:
    failCli("--port is not 1-65535: '" & value & "'")

proc parseCli*(args: seq[string]): CliOptions =
  ## `args` is the argv without the program name.
  const valueFlags = ["--config", "--address", "--port", "--log"]
  var i = 0
  while i < args.len:
    let arg = args[i]
    if not arg.startsWith("--"):
      failCli("unexpected argument '" & arg & "'")
    var name = arg
    var value = ""
    var inlineValue = false
    let eq = arg.find('=')
    if eq >= 0:
      name = arg[0 ..< eq]
      value = arg[eq + 1 .. ^1]
      inlineValue = true
    if name == "--help":
      if inlineValue:
        failCli("--help takes no value")
      result.help = true
      inc i
      continue
    if name notin valueFlags:
      failCli("unknown flag '" & name & "'")
    if not inlineValue:
      if i + 1 >= args.len:
        failCli(name & " needs a value")
      value = args[i + 1]
      inc i
    case name
    of "--config":
      result.configPath = value
    of "--address":
      if not isIpLiteral(value):
        failCli("--address is not an IP literal: '" & value & "'")
      result.address = value
      result.hasAddress = true
    of "--port":
      result.port = parsePort(value)
      result.hasPort = true
    of "--log":
      result.logPath = value
      result.hasLog = true
    else:
      discard
    inc i
  if result.help:
    return
  if result.configPath.len == 0:
    failCli("--config is required")

# ------------------------------------------------------------------- config ---

proc failConfig(msg: string) =
  raise newException(ConfigError, msg)

proc optionalString(node: JsonNode, key, ctx: string): string =
  let child = node{key}
  if child == nil or child.kind == JNull:
    return ""
  if child.kind != JString:
    failConfig(ctx & "." & key & " must be a string")
  child.getStr()

proc effortRank*(effort: string): int =
  ## The position of `effort` in `EffortRanks`, or -1 when this gateway does not
  ## rank that name. -1 is a real answer, not an error: an unranked value is one
  ## kori cannot compare, so it is forwarded untouched rather than guessed at.
  for index, name in EffortRanks:
    if name == effort:
      return index
  -1

proc loadConfigText*(raw, path: string): Config =
  ## The parse of one config document, separated from the read so the write path
  ## can validate a patched document before it replaces the file on disk.
  result.headerStreamBaseMs = HeaderDeadlineStreamMs
  result.headerStreamPerKiBMs = HeaderDeadlineStreamPerKiBMs
  result.headerStreamMaxMs = HeaderDeadlineStreamMaxMs
  result.headerNonStreamMs = HeaderDeadlineNonStreamMs
  result.overridesLegs = initTable[string, bool]()
  result.overridesModels = initTable[string, bool]()
  var root: JsonNode
  try:
    root = parseJson(raw)
  except CatchableError:
    failConfig("config '" & path & "' is not valid JSON")
  if root.kind != JObject:
    failConfig("config '" & path & "' must be a JSON object")

  let listen = root{"listen"}
  if listen != nil and listen.kind != JNull:
    if listen.kind != JObject:
      failConfig("listen must be an object")
    result.listenHost = optionalString(listen, "host", "listen")
    let port = listen{"port"}
    if port != nil and port.kind != JNull:
      if port.kind != JInt:
        failConfig("listen.port must be an integer")
      result.listenPort = port.getInt()
      if result.listenPort < 1 or result.listenPort > 65535:
        failConfig("listen.port is not 1-65535")

  let logNode = root{"log"}
  if logNode != nil and logNode.kind != JNull:
    if logNode.kind != JObject:
      failConfig("log must be an object")
    result.logPath = optionalString(logNode, "path", "log")
    # Retention is off unless asked for: an append-only log that renames itself
    # without being told is worse evidence than one that grows.
    let rotate = logNode{"rotate_bytes"}
    if rotate != nil and rotate.kind != JNull:
      if rotate.kind != JInt:
        failConfig("log.rotate_bytes must be an integer")
      if rotate.getInt() < 0:
        failConfig("log.rotate_bytes must not be negative")
      result.logRotateBytes = int64(rotate.getInt())
    result.logKeep = DefaultLogKeep
    let keep = logNode{"keep"}
    if keep != nil and keep.kind != JNull:
      if keep.kind != JInt:
        failConfig("log.keep must be an integer")
      if keep.getInt() < 1 or keep.getInt() > MaxLogKeep:
        failConfig("log.keep must be 1-" & $MaxLogKeep)
      result.logKeep = keep.getInt()

  # DEC-26. The four deadline numbers, with the compiled defaults. A value the
  # config does not name keeps the number this binary shipped with.
  let timeouts = root{"timeouts"}
  if timeouts != nil and timeouts.kind != JNull:
    if timeouts.kind != JObject:
      failConfig("timeouts must be an object")
    for key, spec in timeouts:
      if key notin ["header_ms_stream_base", "header_ms_stream_slope_per_kib",
                    "header_ms_stream_max", "header_ms_non_stream"]:
        failConfig("timeouts." & key & " is not a known timeout")
      if spec.kind != JInt:
        failConfig("timeouts." & key & " must be an integer")
      let value = spec.getInt()
      case key
      of "header_ms_stream_base":
        if value < 100 or value > 600_000:
          failConfig("timeouts.header_ms_stream_base must be 100-600000")
        result.headerStreamBaseMs = value
      of "header_ms_stream_slope_per_kib":
        if value < 0 or value > 1_000:
          failConfig("timeouts.header_ms_stream_slope_per_kib must be 0-1000")
        result.headerStreamPerKiBMs = value
      of "header_ms_stream_max":
        if value < 100 or value > 600_000:
          failConfig("timeouts.header_ms_stream_max must be 100-600000")
        result.headerStreamMaxMs = value
      of "header_ms_non_stream":
        if value < 100 or value > 600_000:
          failConfig("timeouts.header_ms_non_stream must be 100-600000")
        result.headerNonStreamMs = value
      else: discard
  if result.headerStreamBaseMs > result.headerStreamMaxMs:
    failConfig("timeouts.header_ms_stream_base must not exceed header_ms_stream_max")

  # Prices are money, so they are data in the config and never a constant in the
  # binary. USD per million tokens, both directions, keyed by the model id that is
  # actually sent upstream; `*` is the catch-all for a model with no entry.
  let prices = root{"prices"}
  if prices != nil and prices.kind != JNull:
    if prices.kind != JObject:
      failConfig("prices must be an object")
    for model, spec in prices:
      if model.len == 0:
        failConfig("prices has an empty model id")
      if spec.kind != JObject:
        failConfig("prices." & model & " must be an object")
      var price = Price()
      for direction in ["in", "out"]:
        let value = spec{direction}
        if value == nil or value.kind == JNull:
          continue
        var amount: float
        case value.kind
        of JInt: amount = value.getInt().float
        of JFloat: amount = value.getFloat()
        else:
          failConfig("prices." & model & "." & direction & " must be a number")
        if amount < 0:
          failConfig("prices." & model & "." & direction & " must not be negative")
        if direction == "in": price.usdIn = amount else: price.usdOut = amount
      result.prices[model] = price

  let balance = root{"balance"}
  if balance != nil and balance.kind != JNull:
    if balance.kind != JBool:
      failConfig("balance must be true or false")
    result.balance = balance.getBool()

  let systemoneBalance = root{"systemone_balance"}
  if systemoneBalance != nil and systemoneBalance.kind != JNull:
    if systemoneBalance.kind != JBool:
      failConfig("systemone_balance must be true or false")
    result.systemoneBalance = systemoneBalance.getBool()

  let legs = root{"legs"}
  if legs == nil or legs.kind != JArray:
    failConfig("config needs a legs array")
  for index in 0 ..< legs.len:
    let item = legs[index]
    let ctx = "legs[" & $index & "]"
    if item.kind != JObject:
      failConfig(ctx & " must be an object")
    var leg = Leg(role: lrPrimary, weight: 1)
    leg.name = optionalString(item, "name", ctx)
    if leg.name.len == 0:
      failConfig(ctx & ".name is required")
    leg.baseUrl = optionalString(item, "base_url", ctx)
    if leg.baseUrl.len == 0:
      failConfig(ctx & ".base_url is required")
    leg.apiKey = optionalString(item, "api_key", ctx)
    # P1 key pool: `api_keys` is an ordered pool, rotated on a 401 or a quota
    # 429. `api_key` stays supported and is the pool of one when this is absent,
    # so no config in use has to change.
    let apiKeysNode = item{"api_keys"}
    if apiKeysNode != nil and apiKeysNode.kind != JNull:
      if apiKeysNode.kind != JArray:
        failConfig(ctx & ".api_keys must be an array of strings")
      for keyIndex in 0 ..< apiKeysNode.len:
        let value = apiKeysNode[keyIndex]
        if value.kind != JString or value.getStr().len == 0:
          failConfig(ctx & ".api_keys[" & $keyIndex & "] must be a non-empty string")
        leg.apiKeys.add(value.getStr())
      if leg.apiKeys.len == 0:
        failConfig(ctx & ".api_keys must not be empty when the key is present")
    if leg.apiKeys.len == 0 and leg.apiKey.len > 0:
      leg.apiKeys.add(leg.apiKey)
    if leg.apiKeys.len > 1 and item{"oauth"} != nil and item{"oauth"}.kind == JObject:
      # A pool and an oauth block are two answers to the same question, and only
      # one of them can be the bearer. Refuse rather than pick silently.
      failConfig(ctx & " cannot carry both api_keys and oauth")

    # CONTRACT §1: model is optional; the leg name stands in, never a refusal.
    # A model the config names is also what kori sends upstream (DEC-10): the
    # three providers do not share model ids, so the leg's id replaces the
    # caller's on that leg alone. Without it the caller's model passes through.
    leg.model = optionalString(item, "model", ctx)
    if leg.model.len > 0:
      leg.hasModel = true
    else:
      leg.model = leg.name
    let headers = item{"headers"}
    if headers != nil and headers.kind != JNull:
      if headers.kind != JObject:
        failConfig(ctx & ".headers must be an object")
      for key, value in headers:
        if value.kind != JString:
          failConfig(ctx & ".headers." & key & " must be a string")
        leg.headers.add((key, value.getStr()))
    let role = item{"role"}
    if role != nil and role.kind != JNull:
      if role.kind != JString:
        failConfig(ctx & ".role must be a string")
      case role.getStr()
      of "primary": leg.role = lrPrimary
      of "fallback": leg.role = lrFallback
      else: failConfig(ctx & ".role must be primary or fallback")
    let weight = item{"weight"}
    if weight != nil and weight.kind != JNull:
      if weight.kind != JInt:
        failConfig(ctx & ".weight must be an integer")
      leg.weight = weight.getInt()
      # DEC-11, which supersedes DEC-8's refusal of every weight but 1: a weight
      # is now honoured, and it is a small integer so a share always has a defined
      # rounding. 0 or a negative weight would remove a leg from the split without
      # saying so, so it is refused; so is anything above the ceiling.
      if leg.weight < 1 or leg.weight > MaxWeight:
        failConfig(ctx & ".weight must be 1-" & $MaxWeight)
    # P1 retry: how many more dials this leg gets before the walk moves on. The
    # default is 0, so a config that does not name the key keeps 0.6.1's
    # failover-as-the-only-retry behaviour.
    let retries = item{"retries"}
    if retries != nil and retries.kind != JNull:
      if retries.kind != JInt:
        failConfig(ctx & ".retries must be an integer")
      leg.retries = retries.getInt()
      if leg.retries < 0 or leg.retries > MaxRetriesPerLeg:
        failConfig(ctx & ".retries must be 0-" & $MaxRetriesPerLeg)
    # Item 2. A leg can be switched off without leaving the chain, so the order the
    # operator wrote stays the order the walk uses.
    leg.enabled = true
    let enabledNode = item{"enabled"}
    if enabledNode != nil and enabledNode.kind != JNull:
      if enabledNode.kind != JBool:
        failConfig(ctx & ".enabled must be true or false")
      leg.enabled = enabledNode.getBool()
    leg.enabledFile = leg.enabled
    # Item 2. The alias table is per leg: one caller name, one provider id per leg.
    let aliasesNode = item{"aliases"}
    if aliasesNode != nil and aliasesNode.kind != JNull:
      if aliasesNode.kind != JObject:
        failConfig(ctx & ".aliases must be an object")
      for alias, value in aliasesNode:
        if alias.len == 0:
          failConfig(ctx & ".aliases has an empty alias name")
        if value.kind != JString or value.getStr().len == 0:
          failConfig(ctx & ".aliases." & alias & " must be a non-empty string")
        leg.aliases[alias] = value.getStr()
    # Item 4. A leg's effort ceiling. The list is the values this leg accepts;
    # a value outside the rank table is a typo in a config file, so it fails at
    # load with the leg and the value named instead of at request time.
    let effortsNode = item{"efforts"}
    if effortsNode != nil and effortsNode.kind != JNull:
      if effortsNode.kind != JArray:
        failConfig(ctx & ".efforts must be an array of strings")
      for effortIndex in 0 ..< effortsNode.len:
        let value = effortsNode[effortIndex]
        if value.kind != JString:
          failConfig(ctx & ".efforts[" & $effortIndex & "] must be a string")
        let effort = value.getStr()
        if effortRank(effort) < 0:
          failConfig(ctx & ".efforts[" & $effortIndex & "] '" & effort &
                     "' is not a known effort; expected one of " &
                     EffortRanks.join(", "))
        leg.efforts.add(effort)
      leg.hasEfforts = true
    # SPEC §4. A leg with no `oauth` block behaves exactly as it did before: one
    # static bearer from api_key.
    let oauth = item{"oauth"}
    if oauth != nil and oauth.kind != JNull:
      let octx = ctx & ".oauth"
      if oauth.kind != JObject:
        failConfig(octx & " must be an object")
      leg.hasOauth = true
      leg.oauth.tokenUrl = optionalString(oauth, "token_url", octx)
      if leg.oauth.tokenUrl.len == 0:
        failConfig(octx & ".token_url is required")
      let tokenUri = parseUri(leg.oauth.tokenUrl)
      if tokenUri.scheme notin ["http", "https"] or tokenUri.hostname.len == 0:
        failConfig(octx & ".token_url must be an http or https URL")
      leg.oauth.clientId = optionalString(oauth, "client_id", octx)
      if leg.oauth.clientId.len == 0:
        failConfig(octx & ".client_id is required")
      leg.oauth.clientSecret = optionalString(oauth, "client_secret", octx)
      leg.oauth.refreshToken = optionalString(oauth, "refresh_token", octx)
      if leg.oauth.refreshToken.len == 0:
        failConfig(octx & ".refresh_token is required")
      leg.oauth.accessToken = optionalString(oauth, "access_token", octx)
      leg.oauth.refreshSkewSeconds = DefaultRefreshSkewS
      let expiresAt = oauth{"expires_at"}
      if expiresAt != nil and expiresAt.kind != JNull:
        case expiresAt.kind
        of JInt: leg.oauth.expiresAt = expiresAt.getInt().float
        of JFloat: leg.oauth.expiresAt = expiresAt.getFloat()
        else:
          failConfig(octx & ".expires_at must be epoch seconds")
        if leg.oauth.expiresAt < 0:
          failConfig(octx & ".expires_at must not be negative")
      let skew = oauth{"refresh_skew_seconds"}
      if skew != nil and skew.kind != JNull:
        if skew.kind != JInt:
          failConfig(octx & ".refresh_skew_seconds must be an integer")
        leg.oauth.refreshSkewSeconds = skew.getInt()
        if leg.oauth.refreshSkewSeconds < 0:
          failConfig(octx & ".refresh_skew_seconds must not be negative")
    result.legs.add(leg)
  if result.legs.len == 0:
    failConfig("config needs at least one leg")

  # DEC-27. `overrides` is the dashboard's switch block: two maps of name -> bool.
  # It is parsed after the legs so a name that matches nothing is a load error
  # rather than a switch that silently does nothing.
  let overrides = root{"overrides"}
  if overrides != nil and overrides.kind != JNull:
    if overrides.kind != JObject:
      failConfig("overrides must be an object")
    for key, _ in overrides:
      if key notin ["legs", "models", "updated_at"]:
        failConfig("overrides." & key & " is not a known key")
    let updated = overrides{"updated_at"}
    if updated != nil and updated.kind != JNull:
      if updated.kind != JString:
        failConfig("overrides.updated_at must be a string")
      result.overridesUpdatedAt = updated.getStr()
    let legOverrides = overrides{"legs"}
    if legOverrides != nil and legOverrides.kind != JNull:
      if legOverrides.kind != JObject:
        failConfig("overrides.legs must be an object")
      for name, value in legOverrides:
        if value.kind != JBool:
          failConfig("overrides.legs." & name & " must be true or false")
        var known = false
        for leg in result.legs:
          if leg.name == name:
            known = true
            break
        if not known:
          failConfig("overrides.legs." & name & " names no leg")
        result.overridesLegs[name] = value.getBool()
    let modelOverrides = overrides{"models"}
    if modelOverrides != nil and modelOverrides.kind != JNull:
      if modelOverrides.kind != JObject:
        failConfig("overrides.models must be an object")
      for alias, value in modelOverrides:
        if value.kind != JBool:
          failConfig("overrides.models." & alias & " must be true or false")
        var known = false
        for leg in result.legs:
          if leg.aliases.hasKey(alias):
            known = true
            break
        if not known:
          failConfig("overrides.models." & alias & " names no model alias")
        result.overridesModels[alias] = value.getBool()
    for index in 0 ..< result.legs.len:
      let name = result.legs[index].name
      if result.overridesLegs.hasKey(name):
        result.legs[index].enabled = result.overridesLegs[name]

  # DEC-19. `systemone` is a second door with its own ordered legs. It is
  # optional: a config without it serves the chat door exactly as before and
  # answers 404 on `/v1/systemone`, so no existing config changes behaviour.
  let systemone = root{"systemone"}
  if systemone != nil and systemone.kind != JNull:
    if systemone.kind != JObject:
      failConfig("systemone must be an object")
    let soLegs = systemone{"legs"}
    if soLegs == nil or soLegs.kind != JArray:
      failConfig("systemone needs a legs array")
    for index in 0 ..< soLegs.len:
      let item = soLegs[index]
      let ctx = "systemone.legs[" & $index & "]"
      if item.kind != JObject:
        failConfig(ctx & " must be an object")
      var leg = SystemoneLeg(enabled: true)
      leg.name = optionalString(item, "name", ctx)
      if leg.name.len == 0:
        failConfig(ctx & ".name is required")
      leg.baseUrl = optionalString(item, "base_url", ctx)
      if leg.baseUrl.len == 0:
        failConfig(ctx & ".base_url is required")
      leg.apiKey = optionalString(item, "api_key", ctx)
      # Required here, unlike a chat leg: a System One request names a model, and
      # the whole point of this door is that kori owns which id reaches which
      # provider. An empty id would forward a caller string that commandcode
      # rejects with its own 400.
      leg.model = optionalString(item, "model", ctx)
      if leg.model.len == 0:
        failConfig(ctx & ".model is required")
      let headers = item{"headers"}
      if headers != nil and headers.kind != JNull:
        if headers.kind != JObject:
          failConfig(ctx & ".headers must be an object")
        for key, value in headers:
          if value.kind != JString:
            failConfig(ctx & ".headers." & key & " must be a string")
          leg.headers.add((key, value.getStr()))
      let enabledNode = item{"enabled"}
      if enabledNode != nil and enabledNode.kind != JNull:
        if enabledNode.kind != JBool:
          failConfig(ctx & ".enabled must be true or false")
        leg.enabled = enabledNode.getBool()
      # DEC-28. The same 1-1000 share as a chat leg, and the same reason for
      # refusing 0: it would silently remove a leg from the split. Absent means 1,
      # so every config written before this key existed balances evenly.
      let weightNode = item{"weight"}
      if weightNode != nil and weightNode.kind != JNull:
        if weightNode.kind != JInt:
          failConfig(ctx & ".weight must be an integer")
        leg.weight = weightNode.getInt()
        if leg.weight < 1 or leg.weight > MaxWeight:
          failConfig(ctx & ".weight must be 1-" & $MaxWeight)
      else:
        leg.weight = 1
      result.systemone.add leg
    if result.systemone.len == 0:
      failConfig("systemone.legs must not be empty when the block is present")

proc loadConfig*(path: string): Config =
  var raw: string
  try:
    raw = readFile(path)
  except CatchableError as e:
    failConfig("cannot read config '" & path & "': " & e.msg)
  loadConfigText(raw, path)

proc applyCli*(cfg: var Config, cli: CliOptions) =
  ## CLI > config > built-in default, in that order (CONTRACT §2).
  if cli.hasAddress:
    cfg.listenHost = cli.address
  elif cfg.listenHost.len == 0:
    cfg.listenHost = DefaultHost
  if not isIpLiteral(cfg.listenHost):
    failConfig("listen address is not an IP literal: '" & cfg.listenHost & "'")
  if cli.hasPort:
    cfg.listenPort = cli.port
  elif cfg.listenPort == 0:
    cfg.listenPort = DefaultPort
  if cli.hasLog:
    cfg.logPath = cli.logPath
  if cfg.logPath.len == 0:
    failConfig("no log path: pass --log or set log.path in the config")

proc credentialRefs*(configPath: string, legCount: int): seq[string] =
  ## `<path>:<line>` for each leg's api_key, never the value. If the file cannot
  ## be read back or the count does not line up, the path alone is the ref.
  var refs: seq[string]
  try:
    let text = readFile(configPath)
    var number = 0
    for line in text.splitLines():
      inc number
      if line.contains("\"api_key\""):
        refs.add(configPath & ":" & $number)
  except CatchableError:
    discard
  if refs.len != legCount:
    return newSeq[string](legCount)
  refs

proc writeFileAtomic*(path, content: string): bool =
  ## A temp file beside the target, opened 0600 before a byte is written, then
  ## renamed over it: a reader sees the old file or the new one, never half of one.
  let tmp = path & ".tmp"
  let fd = posix.open(tmp.cstring, O_WRONLY or O_CREAT or O_TRUNC, Mode(0o600))
  if fd < 0:
    return false
  var offset = 0
  var failed = false
  while offset < content.len:
    let written = posix.write(fd, unsafeAddr content[offset], content.len - offset)
    if written <= 0:
      failed = true
      break
    offset += written
  if not failed:
    discard posix.fsync(fd)
  discard posix.close(fd)
  if failed:
    discard posix.unlink(tmp.cstring)
    return false
  try:
    moveFile(tmp, path)
    true
  except CatchableError:
    discard posix.unlink(tmp.cstring)
    false
