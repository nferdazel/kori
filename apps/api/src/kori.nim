# kori — in-house LLM provider gateway.
#
# Composition root and transport bridge. The gateway's internals live in
# `apps/api/src/korilib/` (types, json_util, config, log_store, router, upstream,
# admin) and are re-exported here so callers and unit tests import one entry
# point. Handlers run on the transport's worker threads; only the dispatcher
# loop in `main()` touches the gateway.
#
# Deliberately absent, and not to be reported as done: every chat-shaped
# convenience endpoint (messages, responses, embeddings, images, audio, batch),
# protocol translation between chat and System One, spend caps and cache, caller
# identity, a second replica, and compression of rotated logs.
# docs/ARCHITECTURE.md, "Not built", is the list this comment must agree with.

import std/[asyncdispatch, asyncnet, atomics, exitprocs, monotimes, options, os,
            posix, strutils, tables, times]

import qummy except Request

import korilib/[types, json_util, config, log_store, router, upstream, admin]
export types, json_util, config, log_store, router, upstream, admin

# ----------------------------------------------------------------- shutdown ---

const
  TransportLogIntervalNs = 5_000_000_000'i64
  TransportLogMaxBytes = 256

var
  stopSignalNumber {.volatile.}: cint = 0
  wakePipe: array[2, cint] = [-1'i32, -1'i32]
  wakePending: Atomic[bool]
  shuttingDown: Atomic[bool]
  pendingHandoffs: Atomic[int]
  transportLogLastNs: Atomic[int64]
  transportLogSuppressed: Atomic[int]

proc notifyWake() {.noconv, gcsafe.} =
  ## Coalesced wakeup: at most one byte in flight per drain cycle.
  ## Async-signal-safe (lock-free atomic + non-blocking write(2) preserving errno).
  {.gcsafe.}:
    let fd = wakePipe[1]
    if fd < 0:
      return
    if not wakePending.exchange(true, moSequentiallyConsistent):
      let savedErrno = errno
      var b: uint8 = 1
      while true:
        let n = posix.write(fd, addr b, 1)
        if n >= 0 or errno != EINTR:
          break
      errno = savedErrno

proc onStopSignal(signalNumber: cint) {.noconv.} =
  ## Signal context: one store and a coalesced 1-byte pipe write, no allocation, no lock.
  stopSignalNumber = signalNumber
  notifyWake()

proc onReloadSignal(signalNumber: cint) {.noconv.} =
  ## SIGHUP only raises a flag and wakes the dispatcher. The parse happens on the
  ## event loop, where an allocation is allowed and a failure can be reported
  ## without touching the running router.
  reloadRequested = true
  notifyWake()

proc installSignalAction(signum: cint, handler: proc(x: cint) {.noconv.}) =
  var sa: Sigaction
  sa.sa_handler = handler
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = 0
  discard posix.sigaction(signum, sa, nil)

proc installStopHandlers*() =
  ## SIGTERM is what `podman stop` and systemd send; SIGINT is what a terminal
  ## sends. Both take the same path, so a stop in development proves the stop in
  ## the container. SIGHUP is the reload, and it is a flag the loop reads, never
  ## work done in the handler. SIGPIPE is ignored so broken sockets or pipes
  ## never terminate the process.
  installSignalAction(SIGTERM, onStopSignal)
  installSignalAction(SIGINT, onStopSignal)
  installSignalAction(SIGHUP, onReloadSignal)
  installSignalAction(SIGPIPE, SIG_IGN)

proc stopSignalName*(signalNumber: cint): string =
  case int(signalNumber)
  of 1: "SIGHUP"
  of 2: "SIGINT"
  of 15: "SIGTERM"
  else: "signal " & $int(signalNumber)

proc setPipeFlags(fd: cint): bool =
  let fdFlags = fcntl(fd, F_GETFD)
  if fdFlags < 0 or fcntl(fd, F_SETFD, fdFlags or FD_CLOEXEC) < 0:
    return false
  let flFlags = fcntl(fd, F_GETFL)
  if flFlags < 0 or fcntl(fd, F_SETFL, flFlags or O_NONBLOCK) < 0:
    return false
  true

proc closeWakePipeAtExit() {.noconv.} =
  for i in countdown(1, 0):
    if wakePipe[i] >= 0:
      let fd = wakePipe[i]
      wakePipe[i] = -1
      discard posix.close(fd)

proc transportLogHandler(level: LogLevel, args: varargs[string]) {.gcsafe.} =
  ## Rate-limited error logger for Qummy. Ignores Debug/Info (which may include
  ## client parser details) and strips control characters to bound stderr lines.
  if level < ErrorLevel:
    return
  {.gcsafe.}:
    let nowNs = getMonoTime().ticks
    var prev = transportLogLastNs.load(moRelaxed)
    var allowed = false
    while true:
      if prev != 0 and nowNs - prev < TransportLogIntervalNs:
        break
      if transportLogLastNs.compareExchange(prev, nowNs, moRelaxed, moRelaxed):
        allowed = true
        break
    if not allowed:
      discard transportLogSuppressed.fetchAdd(1, moRelaxed)
      return
    let suppressed = transportLogSuppressed.exchange(0, moRelaxed)
    var msg = newStringOfCap(TransportLogMaxBytes)
    for arg in args:
      for ch in arg:
        if msg.len >= TransportLogMaxBytes:
          break
        if ch in {'\r', '\n'}:
          msg.add ' '
        elif ord(ch) >= 0x20 and ord(ch) != 0x7f:
          msg.add ch
      if msg.len >= TransportLogMaxBytes:
        break
    var line = "kori[transport]: " & msg
    if suppressed > 0:
      line.add " (" & $suppressed & " suppressed)"
    try:
      stderr.writeLine(line)
    except CatchableError:
      discard

type
  Job = object
    wire: QummyRequest
    done: ptr Channel[bool]

  ActiveJob = ref object
    wire: QummyRequest
    done: ptr Channel[bool]
    signaled: bool

  ServeArgs = object
    server: Server
    port: int
    address: string

var
  ## Unbounded: the transport's task queue is the bound, and a request here is
  ## already counted against it.
  jobQueue: Channel[Job]
  dispatchGateway: Gateway
  dispatchServer: Server
  ## Dispatcher-thread-only state for the wakeup waiter and active in-flight jobs.
  wakeWaiter {.threadvar.}: Future[void]
  activeJobs {.threadvar.}: seq[ActiveJob]
  ## -1 until `drain` decides a stop; read by `main` after `serve`.
  shutdownCode {.volatile.}: int = -1
  ## Written by the `serve` thread, read after `joinThread`, which is why a plain
  ## `string` is safe.
  serveFailure: string

# --------------------------------------------------------------- dispatcher ---
#
# The transport frees a request when its handler returns, and kori's async code wants
# one thread to own the gateway. So the worker hands the request over and parks, one
# dispatcher thread serves it, and the worker is released after the answer is queued.
# Measured: ten concurrent 1 s requests finish in 1.02 s, SSE included.

proc rawQuery(uri: string): string =
  ## The query as the caller wrote it. The transport decodes the path but keeps the
  ## target raw, and `parseQuery` decodes, so a decoded string here would decode twice.
  let mark = uri.find('?')
  if mark < 0:
    return ""
  result = uri[mark + 1 .. ^1]
  let fragment = result.find('#')
  if fragment >= 0:
    result.setLen(fragment)

proc ownString(value: string): string =
  ## A private copy of a transport string. Payloads are refcounted and the worker frees
  ## the transport's copy when the request is released, so sharing one would put its
  ## count on two threads. Only paths, methods, peer IP and header values go through here.
  result = newString(value.len)
  if value.len > 0:
    copyMem(result[0].addr, value[0].unsafeAddr, value.len)

proc ownHeaders(headers: HttpHeaders): HttpHeaders =
  for (name, value) in headers:
    result.add (ownString(name), ownString(value))

proc fromWire(wire: QummyRequest): Request =
  ## The transport's request as the router sees it. Small strings are copied once. The
  ## body is not: `body` reads it out of `wire`, which stays alive for this call.
  result.wire = wire
  result.httpMethod = ownString(wire.httpMethod)
  let rawPath = rawTargetPath(wire.uri)
  if rawPath.isSome:
    result.path = ownString(rawPath.get)
    result.query = rawQuery(wire.uri)
  result.remoteIp = ownString(wire.remoteAddress)
  result.headers = ownHeaders(wire.headers)

proc drainWakePipe(): bool {.gcsafe.} =
  ## Drains all pending bytes from the wakeup pipe. Returns false on EOF
  ## (write end closed) so the persistent read callback unregisters instead of spinning.
  if wakePipe[0] < 0:
    return false
  var buf: array[64, byte]
  while true:
    let n = posix.read(wakePipe[0], addr buf[0], sizeof(buf))
    if n > 0:
      continue
    if n == 0:
      return false
    if errno == EINTR:
      continue
    return true

proc onWakeReadable(fd: AsyncFD): bool {.gcsafe.} =
  let alive = drainWakePipe()
  if wakeWaiter != nil and not wakeWaiter.finished:
    let waiter = wakeWaiter
    wakeWaiter = nil
    waiter.complete()
  not alive

proc waitWake(timeoutMs: int) {.async.} =
  if wakePipe[0] < 0:
    await sleepAsync(timeoutMs)
    return
  let waiter = newFuture[void]("kori.wake")
  wakeWaiter = waiter
  try:
    discard await withTimeout(waiter, timeoutMs)
  finally:
    if wakeWaiter == waiter:
      wakeWaiter = nil

proc closeSocketQuietly(socket: AsyncSocket) =
  if socket.isNil:
    return
  try:
    socket.close()
  except CatchableError:
    discard

proc closeIdleConns(gateway: Gateway) =
  if gateway.idleConns.len == 0:
    return
  for _, conns in gateway.idleConns:
    for pooled in conns:
      closeSocketQuietly(pooled.socket)
  gateway.idleConns.clear()

proc cancelActiveSockets(gateway: Gateway) =
  # Snapshot before closing: socket.close() may invoke async callbacks that
  # mutate `gateway.activeSockets`.
  let sockets = gateway.activeSockets
  gateway.activeSockets.setLen(0)
  for sock in sockets:
    closeSocketQuietly(sock)

proc respondShuttingDown(wire: QummyRequest) {.gcsafe.} =
  var headers: HttpHeaders
  headers["Content-Type"] = "application/json"
  headers["Cache-Control"] = "no-store"
  headers["X-Content-Type-Options"] = "nosniff"
  headers["Connection"] = "close"
  headers["Retry-After"] = "5"
  wire.respond(503, headers,
    "{\"error\":{\"type\":\"shutting_down\",\"message\":\"gateway is shutting down\"}}")

proc finishActiveJob(entry: ActiveJob) =
  if not entry.signaled:
    entry.signaled = true
    entry.done[].send(true)
  let idx = activeJobs.find(entry)
  if idx >= 0:
    activeJobs.del(idx)

proc rejectQueuedJobs() =
  while true:
    let next = tryRecv(jobQueue)
    if not next.dataAvailable:
      break
    if next.msg.wire != nil and not next.msg.wire.isResponded:
      respondShuttingDown(next.msg.wire)
    next.msg.done[].send(true)

proc runJob(gateway: Gateway, job: Job) {.async.} =
  ## One request on the dispatcher's loop, running kori's async code unchanged.
  ## `finally` releases the parked worker even when the dispatch raised.
  let entry = ActiveJob(wire: job.wire, done: job.done, signaled: false)
  activeJobs.add(entry)
  try:
    await gateway.dispatch(fromWire(job.wire))
  except Exception as error:
    # `Exception`, not `CatchableError`: one request's Defect must not take down the
    # thread serving the rest. With nothing written, the transport answers 500.
    stderr.writeLine("kori: request failed after handoff: " & error.msg)
  finally:
    finishActiveJob(entry)
    if (reloadRequested or stopSignalNumber != 0) and gateway.inFlight == 0:
      notifyWake()

proc drain(gateway: Gateway) {.async.} =
  ## Stop accepting, finish what is in flight inside ShutdownDrainMs, then set the exit
  ## code: 0 drained, 75 at the ceiling with work left.
  ##
  ## `close` first: it stops accepting and starts the transport's drain, which holds the
  ## connections and flushes queued bytes but does not run the async work behind them,
  ## so this loop keeps serving the jobs already handed over concurrently.
  let started = epochTime()
  let draining = gateway.inFlight
  stderr.writeLine("kori: " & stopSignalName(stopSignalNumber) &
                   " received, listener closed, draining " & $draining &
                   " in-flight connection(s)")
  if dispatchServer != nil:
    dispatchServer.close()
  # Two quiet ticks, not one: a worker dispatched just before `close` may still be on
  # its way to the queue.
  var idlePolls = 0
  while idlePolls < 2:
    discard drainWakePipe()
    wakePending.store(false, moSequentiallyConsistent)
    var served = false
    while true:
      let next = tryRecv(jobQueue)
      if not next.dataAvailable:
        break
      served = true
      asyncCheck runJob(gateway, next.msg)
    if served or gateway.inFlight > 0:
      idlePolls = 0
    else:
      inc idlePolls
      if idlePolls >= 2:
        break
    let remainingMs = ShutdownDrainMs - int((epochTime() - started) * 1000.0)
    if remainingMs <= 0:
      break
    await waitWake(min(ShutdownPollMs, remainingMs))
  let elapsedMs = int((epochTime() - started) * 1000.0)
  let remaining = gateway.inFlight
  shuttingDown.store(true, moSequentiallyConsistent)
  closeIdleConns(gateway)
  if remaining > 0:
    cancelActiveSockets(gateway)
    # Give async handlers a brief window to unwind their `finally` blocks cleanly.
    await sleepAsync(100)
  # Wait for any worker that passed `shuttingDown` before our store to finish
  # `jobQueue.send` so `rejectQueuedJobs` never misses a parked worker.
  while pendingHandoffs.load(moSequentiallyConsistent) > 0:
    await sleepAsync(1)
  rejectQueuedJobs()
  while activeJobs.len > 0:
    let entry = activeJobs[^1]
    if not entry.signaled and entry.wire != nil and not entry.wire.isResponded:
      respondShuttingDown(entry.wire)
    finishActiveJob(entry)
  if remaining > 0:
    # 75 is not in RestartPreventExitStatus: the service comes back on its own and the
    # journal keeps the line saying the drain was cut short.
    stderr.writeLine("kori: shutdown complete, drained " &
                     $max(draining - remaining, 0) & " of " & $draining &
                     " connection(s) in " & $elapsedMs & " ms, " & $remaining &
                     " still in flight at the " & $ShutdownDrainMs & " ms ceiling")
    shutdownCode = 75
  else:
    stderr.writeLine("kori: shutdown complete, drained " & $draining &
                     " connection(s) in " & $elapsedMs & " ms, exit 0")
    shutdownCode = 0

proc transportHandler(wire: QummyRequest) {.gcsafe.} =
  ## Runs on a worker thread. Returns only after the dispatcher has queued the whole
  ## answer; earlier would let the transport free a request still being read.
  {.gcsafe.}:
    var done: Channel[bool]
    var queued = false
    discard pendingHandoffs.fetchAdd(1, moSequentiallyConsistent)
    try:
      if not shuttingDown.load(moSequentiallyConsistent):
        done.open()
        jobQueue.send(Job(wire: wire, done: addr done))
        queued = true
        notifyWake()
    finally:
      discard pendingHandoffs.fetchSub(1, moSequentiallyConsistent)
    if not queued:
      respondShuttingDown(wire)
      return
    discard done.recv()
    done.close()

proc dispatcherLoop() {.async.} =
  ## The only thread that touches `Gateway`. It serves queued requests, applies a
  ## SIGHUP reload between them, and decides the shutdown.
  if wakePipe[0] >= 0:
    let wakeFd = AsyncFD(wakePipe[0])
    register(wakeFd)
    addRead(wakeFd, onWakeReadable)
  defer:
    wakeWaiter = nil
    if wakePipe[0] >= 0:
      try:
        unregister(AsyncFD(wakePipe[0]))
      except CatchableError:
        discard
  while shutdownCode < 0:
    discard drainWakePipe()
    wakePending.store(false, moSequentiallyConsistent)
    while true:
      let next = tryRecv(jobQueue)
      if not next.dataAvailable:
        break
      asyncCheck runJob(dispatchGateway, next.msg)
    # A reload swaps the leg list and a request mid-walk holds indices into the old
    # one, so it waits for the last request. A long stream delays it, which is fine:
    # no request is ever pointed at another leg's state.
    if reloadRequested and dispatchGateway.inFlight == 0:
      reloadRequested = false
      discard dispatchGateway.reloadConfig()
    if stopSignalNumber != 0:
      await drain(dispatchGateway)
      return
    if wakePipe[0] >= 0:
      let waiter = newFuture[void]("kori.wake")
      wakeWaiter = waiter
      await waiter
    else:
      await sleepAsync(ShutdownPollMs)

proc dispatcherProc() {.thread.} =
  ## `cast(gcsafe)` because this is the only thread that touches the gateway; workers
  ## reach it through `jobQueue`, a Channel.
  {.cast(gcsafe).}:
    waitFor dispatcherLoop()

proc serveProc(args: ServeArgs) {.thread.} =
  ## `serve` runs the main reactor on its caller and returns once `close` drained it.
  ## `serveFailure` is written here and read after `joinThread`.
  try:
    args.server.serve(Port(args.port), args.address)
  except QummyError as error:
    {.cast(gcsafe).}:
      serveFailure = error.msg

# ---------------------------------------------------------------------- main ---

proc closeLogAtExit() {.noconv.} =
  if logFdToClose >= 0:
    discard posix.close(logFdToClose)
    logFdToClose = -1

proc main() =
  var cli: CliOptions
  try:
    cli = parseCli(commandLineParams())
  except CliError as error:
    stderr.writeLine("kori: " & error.msg & " — " & usageLine())
    quit(2)

  if cli.help:
    stdout.write(usageText())
    quit(0)

  var cfg: Config
  try:
    cfg = loadConfig(cli.configPath)
    applyCli(cfg, cli)
  except ConfigError as error:
    stderr.writeLine("kori: " & error.msg)
    quit(2)

  var requestLog: RequestLog
  try:
    requestLog = openRequestLog(cfg.logPath, cfg.logRotateBytes, cfg.logKeep)
  except ConfigError as error:
    stderr.writeLine("kori: " & error.msg)
    quit(2)
  addExitProc(closeLogAtExit)

  if posix.pipe(wakePipe) != 0 or not setPipeFlags(wakePipe[0]) or
     not setPipeFlags(wakePipe[1]):
    stderr.writeLine("kori: cannot create wakeup pipe: errno " & $errno)
    closeWakePipeAtExit()
    quit(1)
  addExitProc(closeWakePipeAtExit)

  let gateway = newGateway(cfg, requestLog,
                           cfg.listenHost & ":" & $cfg.listenPort)
  gateway.configPath = cli.configPath
  gateway.cli = cli
  gateway.credentialRefs = credentialRefs(cli.configPath, cfg.legs.len)
  gateway.logLines = log_store.countLines(cfg.logPath)
  try:
    gateway.configModifiedAt = rfc3339(getLastModificationTime(cli.configPath).local)
  except CatchableError:
    discard

  stderr.writeLine("kori " & KoriVersion & " (" & KoriRevision & ") listening on " &
                   gateway.listenAddr & ", log " & cfg.logPath)

  installStopHandlers()

  # The transport first, so a signal that arrives during startup finds a server to
  # close instead of a half-built one.
  jobQueue.open()
  dispatchGateway = gateway
  var transportConfig = defaultServerConfig()
  transportConfig.workerThreads = WorkerThreads
  # Single-dispatcher gateway: keep one reactor so Linux does not enable SO_REUSEPORT
  # and socket bind conflicts fail fast.
  transportConfig.ioThreads = 1
  transportConfig.maxBodyLen = MaxRequestBytes
  transportConfig.maxHeadersLen = MaxHeaderBytes
  transportConfig.maxQueuedTasks = MaxQueuedRequests
  transportConfig.headerTimeout = ReadTimeoutMs.float / 1000.0
  transportConfig.bodyTimeout = BodyTimeoutS
  transportConfig.idleTimeout = IdleTimeoutS
  transportConfig.writeTimeout = WriteTimeoutS
  transportConfig.shutdownDrainTimeout = TransportDrainS
  transportConfig.overloadRetryAfter = 5
  # Kori owns SIGTERM/SIGINT graceful drain and SIGHUP config reload via installStopHandlers.
  transportConfig.installSignalHandlers = false
  dispatchServer = newServer(
    transportHandler,
    logHandler = transportLogHandler,
    config = transportConfig)
  gateway.transportMetrics = proc(): string =
    if dispatchServer == nil:
      return ""
    prometheusMetrics(dispatchServer, prefix = "kori_transport")

  var dispatcher: Thread[void]
  createThread(dispatcher, dispatcherProc)
  var serving: Thread[ServeArgs]
  createThread(serving, serveProc,
               ServeArgs(server: dispatchServer, port: cfg.listenPort,
                         address: cfg.listenHost))
  # `serve` returns only after the server drained and tore itself down, so nothing else
  # holds the gateway or the reactor past this point.
  joinThread(serving)
  if stopSignalNumber == 0:
    # No stop signal: the listener died on its own (a lost bind race, a reactor
    # fault), so this is a failure and the reason is the only useful output.
    stderr.writeLine("kori: " &
                     (if serveFailure.len > 0: serveFailure
                      else: "the listener stopped without a stop signal"))
    quit(1)
  # `drain` owns the exit code and both log lines; it may still be writing the second
  # one when the transport's drain ends, so join it before `quit`.
  joinThread(dispatcher)
  quit(max(shutdownCode, 0))

when isMainModule:
  main()
