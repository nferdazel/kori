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

import std/[asyncdispatch, exitprocs, options, os, posix, strutils, times]

import qummy except Request

import korilib/[types, json_util, config, log_store, router, upstream, admin]
export types, json_util, config, log_store, router, upstream, admin

# ----------------------------------------------------------------- shutdown ---

var stopSignalNumber {.volatile.}: cint = 0

proc onStopSignal(signalNumber: cint) {.noconv.} =
  ## Signal context: one store, no allocation, no lock, no logging.
  stopSignalNumber = signalNumber

proc onReloadSignal(signalNumber: cint) {.noconv.} =
  ## SIGHUP only raises a flag. The parse happens on the event loop, where an
  ## allocation is allowed and a failure can be reported without touching the
  ## running router.
  reloadRequested = true

proc installStopHandlers*() =
  ## SIGTERM is what `podman stop` and systemd send; SIGINT is what a terminal
  ## sends. Both take the same path, so a stop in development proves the stop in
  ## the container. SIGHUP is the reload, and it is a flag the loop reads, never
  ## work done in the handler.
  discard posix.signal(SIGTERM, onStopSignal)
  discard posix.signal(SIGINT, onStopSignal)
  discard posix.signal(SIGHUP, onReloadSignal)

proc stopSignalName*(signalNumber: cint): string =
  case int(signalNumber)
  of 1: "SIGHUP"
  of 2: "SIGINT"
  of 15: "SIGTERM"
  else: "signal " & $int(signalNumber)

type
  Job = object
    wire: QummyRequest
    done: ptr Channel[bool]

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
  ## count on two threads. Only paths, methods and header values go through here.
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
  result.headers = ownHeaders(wire.headers)

proc runJob(gateway: Gateway, job: Job) {.async.} =
  ## One request on the dispatcher's loop, running kori's async code unchanged.
  ## `finally` releases the parked worker even when the dispatch raised.
  try:
    await gateway.dispatch(fromWire(job.wire))
  except Exception as error:
    # `Exception`, not `CatchableError`: one request's Defect must not take down the
    # thread serving the rest. With nothing written, the transport answers 500.
    stderr.writeLine("kori: request failed after handoff: " & error.msg)
  finally:
    job.done[].send(true)

proc drain(gateway: Gateway) {.async.} =
  ## Stop accepting, finish what is in flight inside ShutdownDrainMs, then set the exit
  ## code: 0 drained, 75 at the ceiling with work left.
  ##
  ## `close` first: it stops accepting and starts the transport's drain, which holds the
  ## connections and flushes queued bytes but does not run the async work behind them,
  ## so this loop keeps serving the jobs already handed over.
  let started = epochTime()
  let draining = gateway.inFlight
  stderr.writeLine("kori: " & stopSignalName(stopSignalNumber) &
                   " received, listener closed, draining " & $draining &
                   " in-flight connection(s)")
  if dispatchServer != nil:
    dispatchServer.close()
  # Two quiet polls, not one: a worker dispatched just before `close` may still be on
  # its way to the queue.
  var idlePolls = 0
  while (epochTime() - started) * 1000.0 < ShutdownDrainMs.float and idlePolls < 2:
    var served = false
    while true:
      let next = tryRecv(jobQueue)
      if not next.dataAvailable:
        break
      served = true
      await runJob(gateway, next.msg)
    if served:
      idlePolls = 0
      continue
    idlePolls = if gateway.inFlight == 0: idlePolls + 1 else: 0
    await sleepAsync(ShutdownPollMs)
  let elapsedMs = int((epochTime() - started) * 1000.0)
  let remaining = gateway.inFlight
  if remaining > 0:
    # 75 is not in RestartPreventExitStatus: the service comes back on its own and the
    # journal keeps the line saying the drain was cut short.
    stderr.writeLine("kori: shutdown complete, drained " &
                     $(draining - remaining) & " of " & $draining &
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
    done.open()
    jobQueue.send(Job(wire: wire, done: addr done))
    discard done.recv()
    done.close()

proc dispatcherLoop() {.async.} =
  ## The only thread that touches `Gateway`. It serves queued requests, applies a
  ## SIGHUP reload between them, and decides the shutdown.
  while shutdownCode < 0:
    var received = false
    while true:
      let next = tryRecv(jobQueue)
      if not next.dataAvailable:
        break
      received = true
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
    # One millisecond after a handoff, so a burst drains in a tick or two; the slow
    # tick otherwise, so a long stream does not spin the loop.
    await sleepAsync(if received: 1 else: ShutdownPollMs)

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
  dispatchServer = newServer(transportHandler, config = serverConfig(
    workerThreads = WorkerThreads,
    maxBodyLen = MaxRequestBytes,
    maxHeadersLen = MaxHeaderBytes,
    maxQueuedTasks = MaxQueuedRequests,
    headerTimeout = ReadTimeoutMs.float / 1000.0,
    bodyTimeout = BodyTimeoutS,
    idleTimeout = IdleTimeoutS,
    writeTimeout = WriteTimeoutS,
    shutdownDrainTimeout = TransportDrainS))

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
