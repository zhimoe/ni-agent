# Local HTTP API + SSE. One worker thread per session; the async loop only routes.

import std/[asynchttpserver, asyncdispatch, asyncnet, atomics, httpcore, json, locks,
            net, options, os, strutils, sysrand, tables, times]
import ./[types, config, trust, provider, session, agent, runtime_factory, event_json,
          state_json, release_info, rewind, file_snapshots, utf8, goal, cli_options]

type
  ServeOptions = object
    host: string
    port: int
    token: string
    workspace: string
    agentDir: string
    modelPattern, providerOverride, cliApiKey: string
    security: Option[SecurityMode]
    sandboxMode: SandboxMode
    noMcp, subagentsEnabled, allowRemote: bool
    maxSessions: int

  DialogInfo = object
    channel: ptr Channel[string]
    kind: string
    action: string
    target: string
    reason: string

  HttpSession = ref object
    id: string
    cwd: string
    bundle: RuntimeBundle
    commands: Channel[string]
    abort: AbortFlag
    busy: Atomic[bool]
    closed: Atomic[bool]
    subscribers: seq[ptr Channel[string]]
    subscribersLock: Lock
    eventSeq: int
    eventHistory: seq[tuple[id: int, payload: string]]
    dialogs: Table[string, DialogInfo]
    dialogsLock: Lock
    nextDialogId: int
    thread: Thread[HttpSession]

  ServeState = ref object
    opts: ServeOptions
    sessions: Table[string, HttpSession]
    stop: Atomic[bool]
    server: AsyncHttpServer

proc randomToken(): string =
  let bytes = urandom(32)
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii())

proc header(req: Request, name: string): string =
  try:
    result = string(req.headers[name])
  except CatchableError:
    result = ""

proc respondJson(req: Request, code: HttpCode, node: JsonNode) =
  discard req.respond(code, encodeJsonUtf8(node),
    newHttpHeaders({"Content-Type": "application/json"}))

proc respondError(req: Request, code: HttpCode, message: string) =
  respondJson(req, code, %*{"error": message})

proc safeTokenEquals(a, b: string): bool =
  if a.len != b.len:
    return false
  var diff = 0
  for i in 0 ..< a.len:
    diff = diff or (ord(a[i]) xor ord(b[i]))
  diff == 0

proc authorized(state: ServeState, req: Request): bool =
  if req.url.path == "/v1/health":
    return true
  let auth = header(req, "authorization")
  if not auth.startsWith("Bearer "):
    return false
  safeTokenEquals(auth[7 .. ^1], state.opts.token)

proc hostAllowed(state: ServeState, host: string): bool =
  let name = host.split(':')[0].toLowerAscii()
  if name in ["127.0.0.1", "localhost", "::1", "[::1]"]:
    return true
  if state.opts.allowRemote:
    return name == state.opts.host.toLowerAscii() or
      name.allCharsInSet({'0'..'9', '.', ':'})
  false

proc originAllowed(req: Request): bool =
  let origin = header(req, "origin")
  if origin.len == 0:
    return true
  let host = header(req, "host")
  origin in ["http://" & host, "https://" & host]

proc publish(session: HttpSession, payload: string) =
  acquire(session.subscribersLock)
  inc session.eventSeq
  let eventId = session.eventSeq
  let framed = $eventId & "\t" & payload
  session.eventHistory.add((eventId, payload))
  if session.eventHistory.len > 512:
    session.eventHistory.delete(0)
  for channel in session.subscribers:
    discard channel[].trySend(framed)
  release(session.subscribersLock)

proc subscribe(session: HttpSession, lastEventId: Option[int]):
    tuple[channel: ptr Channel[string], replay: seq[string]] =
  let channel = cast[ptr Channel[string]](allocShared0(sizeof(Channel[string])))
  channel[].open(256)
  acquire(session.subscribersLock)
  session.subscribers.add(channel)
  if lastEventId.isSome:
    for item in session.eventHistory:
      if item.id > lastEventId.get:
        result.replay.add($item.id & "\t" & item.payload)
  release(session.subscribersLock)
  result.channel = channel

proc unsubscribe(session: HttpSession, channel: ptr Channel[string]) =
  acquire(session.subscribersLock)
  for i, item in session.subscribers:
    if item == channel:
      session.subscribers.delete(i)
      break
  release(session.subscribersLock)
  channel[].close()
  deallocShared(channel)

proc newDialog(session: HttpSession, kind, action, target, reason: string):
    tuple[id: string, channel: ptr Channel[string]] =
  let channel = cast[ptr Channel[string]](allocShared0(sizeof(Channel[string])))
  channel[].open(4)
  acquire(session.dialogsLock)
  inc session.nextDialogId
  let id = "dlg-" & $session.nextDialogId
  session.dialogs[id] = DialogInfo(channel: channel, kind: kind, action: action,
    target: target, reason: reason)
  release(session.dialogsLock)
  (id, channel)

proc removeDialog(session: HttpSession, id: string, channel: ptr Channel[string]) =
  acquire(session.dialogsLock)
  if session.dialogs.hasKey(id) and session.dialogs[id].channel == channel:
    session.dialogs.del(id)
  release(session.dialogsLock)

proc resolveDialog(session: HttpSession, id, decision: string): bool =
  acquire(session.dialogsLock)
  if not session.dialogs.hasKey(id):
    release(session.dialogsLock)
    return false
  let channel = session.dialogs[id].channel
  session.dialogs.del(id)
  release(session.dialogsLock)
  discard channel[].trySend(decision)
  true

proc listDialogs(session: HttpSession): JsonNode =
  result = newJArray()
  acquire(session.dialogsLock)
  for id, dialog in session.dialogs:
    result.add(%*{"dialogId": id, "kind": dialog.kind, "action": dialog.action,
      "target": dialog.target, "reason": dialog.reason})
  release(session.dialogsLock)

proc httpPermission(session: HttpSession, action: PermissionAction,
                    target, reason: string): PermissionDecision =
  if session.closed.load(moRelaxed):
    return pdDeny
  let (id, channel) = newDialog(session, "permission", $action, target, reason)
  try:
    publish(session, encodeJsonUtf8(%*{
      "type": "dialog",
      "dialogId": id,
      "kind": "permission",
      "action": $action,
      "target": target,
      "reason": reason
    }))
    let deadline = epochTime() + 60
    while epochTime() < deadline:
      let (available, decision) = channel[].tryRecv()
      if available:
        return (if decision == "allow": pdAllow else: pdDeny)
      if session.closed.load(moRelaxed):
        return pdDeny
      if not session.abort.isNil and session.abort.aborted:
        return pdDeny
      sleep(20)
    pdDeny
  finally:
    removeDialog(session, id, channel)
    channel[].close()
    deallocShared(channel)

proc httpSessionWorker(session: HttpSession) {.thread, gcsafe.} =
  try:
    while true:
      let raw = session.commands.recv()
      if raw.len == 0:
        break
      let command = try: parseJson(raw)
        except CatchableError: continue
      case command{"op"}.getStr()
      of "prompt":
        session.busy.store(true, moRelaxed)
        session.abort = newAbortFlag()
        let emit = proc(record: JsonNode) =
          publish(session, encodeJsonUtf8(record))
        let onEvent = makeJsonEventPrinter(emit)
        var images: seq[ContentBlock] = @[]
        let imageNodes = command{"images"}
        if not imageNodes.isNil and imageNodes.kind == JArray:
          for item in imageNodes.items:
            let data = item{"data"}.getStr()
            if data.len > 0:
              images.add(imageBlock(data, item{"mimeType"}.getStr("image/png")))
        try:
          {.cast(gcsafe).}:
            discard session.bundle.rt.runPrompt(command{"text"}.getStr(),
              extraImages = images, onEvent = onEvent,
              abort = session.abort, literalPrompt = true)
        except CatchableError as e:
          publish(session, encodeJsonUtf8(%*{"type": "error", "message": e.msg}))
        finally:
          session.busy.store(false, moRelaxed)
          session.abort = nil
      of "compact":
        try:
          {.cast(gcsafe).}:
            discard session.bundle.rt.compactSession(force = true)
        except CatchableError:
          discard
      of "close":
        break
      else:
        discard
  finally:
    {.cast(gcsafe).}: session.bundle.close()
    session.closed.store(true, moRelaxed)

proc buildHttpSession(state: ServeState, cwd: string): HttpSession =
  if not dirExists(cwd):
    raise newException(IOError, "Working directory does not exist: " & cwd)
  if state.opts.workspace.len > 0 and not isPathWithinDir(state.opts.workspace, cwd):
    raise newException(IOError, "cwd is outside the allowed workspace")
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let trusted = resolveProjectTrust(cwd, state.opts.agentDir, preCfg.settings.defaultProjectTrust)
  let cfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = trusted, loadContext = true)
  let session = newSessionManager(cwd, resolveSessionsRoot(cfg, ""), persist = true)
  let httpSession = HttpSession(cwd: cwd, abort: nil)
  httpSession.commands.open(16)
  initLock(httpSession.subscribersLock)
  initLock(httpSession.dialogsLock)
  httpSession.dialogs = initTable[string, DialogInfo]()
  let buildOptions = RuntimeBuildOptions(
    cwd: cwd,
    agentDir: state.opts.agentDir,
    projectTrusted: trusted,
    overrides: RuntimeConfigOverrides(securityMode: state.opts.security),
    securityPrompt: proc(action: PermissionAction, target, reason: string): PermissionDecision =
      httpPermission(httpSession, action, target, reason),
    sandboxMode: state.opts.sandboxMode,
    modelPattern: state.opts.modelPattern,
    providerOverride: state.opts.providerOverride,
    cliApiKey: state.opts.cliApiKey,
    toolOverrides: @[],
    noMcp: state.opts.noMcp,
    subagentsEnabled: state.opts.subagentsEnabled,
    maxTurns: 0
  )
  let bundle = try: buildRuntimeBundle(buildOptions, session, cfg)
    except CatchableError:
      session.close()
      raise
  httpSession.bundle = bundle
  httpSession.id = bundle.rt.session.id
  createThread(httpSession.thread, httpSessionWorker, httpSession)
  result = httpSession

proc sessionDescriptor(session: HttpSession): JsonNode =
  %*{
    "sessionId": session.id,
    "cwd": session.cwd,
    "model": session.bundle.rt.currentModel.id,
    "modelProvider": session.bundle.rt.currentModel.provider,
    "busy": session.busy.load(moRelaxed),
    "messageCount": session.bundle.rt.session.entries.len,
    "sessionPath": session.bundle.rt.session.filePath
  }

proc findSession(state: ServeState, id: string): HttpSession =
  state.sessions.getOrDefault(id)

proc closeHttpSession(state: ServeState, session: HttpSession) =
  if session.isNil or session.closed.load(moRelaxed):
    return
  if not session.abort.isNil:
    session.abort.aborted = true
  discard session.commands.trySend("{\"op\":\"close\"}")
  joinThread(session.thread)
  state.sessions.del(session.id)

proc handleEvents(state: ServeState, req: Request, session: HttpSession) {.async.} =
  var lastEventId = none(int)
  let rawLast = header(req, "last-event-id").strip()
  if rawLast.len > 0:
    let parsed = try: parseInt(rawLast) except ValueError: -1
    if parsed >= 0:
      lastEventId = some(parsed)
  let subscription = subscribe(session, lastEventId)
  try:
    await req.client.send("HTTP/1.1 200 OK\r\n" &
      "Content-Type: text/event-stream\r\n" &
      "Cache-Control: no-cache\r\n" &
      "Connection: keep-alive\r\n" &
      "X-Accel-Buffering: no\r\n\r\n")
    var lastPing = epochTime()
    for framed in subscription.replay:
      let tab = framed.find('\t')
      if tab < 0:
        continue
      try:
        await req.client.send("id: " & framed[0 ..< tab] & "\ndata: " &
          framed[tab + 1 .. ^1] & "\n\n")
      except CatchableError:
        return
    while not state.stop.load(moRelaxed) and not session.closed.load(moRelaxed):
      let (available, framed) = subscription.channel[].tryRecv()
      if available:
        let tab = framed.find('\t')
        if tab >= 0:
          try:
            await req.client.send("id: " & framed[0 ..< tab] & "\ndata: " &
              framed[tab + 1 .. ^1] & "\n\n")
          except CatchableError:
            break
      else:
        await sleepAsync(30)
      if epochTime() - lastPing > 15:
        try:
          await req.client.send(": ping\n\n")
        except CatchableError:
          break
        lastPing = epochTime()
  finally:
    unsubscribe(session, subscription.channel)

proc handleRequest(state: ServeState, req: Request) {.async.} =
  try:
    if not hostAllowed(state, header(req, "host")):
      respondError(req, Http403, "Host is not allowed")
      return
    if not originAllowed(req):
      respondError(req, Http403, "Origin is not allowed")
      return
    if not authorized(state, req):
      respondError(req, Http401, "Unauthorized")
      return

    let path = req.url.path
    if path == "/v1/health":
      respondJson(req, Http200, %*{"status": "ok", "version": NiVersion})
      return
    if not path.startsWith("/v1/"):
      respondError(req, Http404, "Not found")
      return

    if path == "/v1/models" and req.reqMethod == HttpGet:
      var models = newJArray()
      if state.sessions.len > 0:
        for session in state.sessions.values:
          for item in session.bundle.providerRegistry.listSelectableModels(
              session.bundle.cfg, session.bundle.rt.cliApiKey):
            if item.configured:
              models.add(modelToRpcJson(item.model))
      else:
        let cfg = loadConfigBundle(state.opts.workspace, state.opts.agentDir,
          projectTrusted = false, loadContext = false)
        let registry = newProviderRegistry(cfg)
        for item in registry.listSelectableModels(cfg, state.opts.cliApiKey):
          if item.configured:
            models.add(modelToRpcJson(item.model))
      respondJson(req, Http200, %*{"models": models})
      return

    if path == "/v1/sessions" and req.reqMethod == HttpGet:
      var sessions = newJArray()
      for session in state.sessions.values:
        sessions.add(sessionDescriptor(session))
      respondJson(req, Http200, %*{"sessions": sessions})
      return

    if path == "/v1/sessions" and req.reqMethod == HttpPost:
      let body = try: parseJson(req.body)
        except CatchableError:
          respondError(req, Http400, "Invalid JSON body")
          return
      let cwd = body{"cwd"}.getStr(state.opts.workspace)
      if state.sessions.len >= state.opts.maxSessions:
        respondError(req, Http429, "Too many sessions")
        return
      try:
        let session = buildHttpSession(state, cwd)
        state.sessions[session.id] = session
        respondJson(req, Http201, sessionDescriptor(session))
      except CatchableError as e:
        respondError(req, Http400, e.msg)
      return

    if path == "/v1/admin/shutdown" and req.reqMethod == HttpPost:
      state.stop.store(true, moRelaxed)
      await req.respond(Http202, encodeJsonUtf8(%*{"stopping": true}),
        newHttpHeaders({"Content-Type": "application/json"}))
      try:
        state.server.close()
      except CatchableError:
        discard
      return

    let parts = path.split('/')
    # /v1/sessions/{id}[/action]
    if parts.len < 4 or parts[1] != "v1" or parts[2] != "sessions":
      respondError(req, Http404, "Not found")
      return
    let id = parts[3]
    let session = findSession(state, id)
    if session.isNil:
      respondError(req, Http404, "Unknown session")
      return
    let action = if parts.len >= 5: parts[4] else: ""

    case action
    of "":
      if req.reqMethod != HttpGet:
        respondError(req, Http405, "Method not allowed")
      else:
        respondJson(req, Http200, sessionDescriptor(session))
    of "prompt":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      if session.busy.load(moRelaxed):
        respondError(req, Http409, "Session is busy")
        return
      session.busy.store(true, moRelaxed)
      let body = try: parseJson(req.body)
        except CatchableError:
          session.busy.store(false, moRelaxed)
          respondError(req, Http400, "Invalid JSON body")
          return
      var text = body{"text"}.getStr()
      if text.strip().len == 0:
        session.busy.store(false, moRelaxed)
        respondError(req, Http400, "text is required")
        return
      var images = newJArray()
      let imageNodes = body{"images"}
      if not imageNodes.isNil and imageNodes.kind == JArray:
        for item in imageNodes.items:
          if item{"data"}.getStr().len > 0:
            images.add(%*{"data": item{"data"}.getStr(),
              "mimeType": item{"mimeType"}.getStr("image/png")})
      let turnId = $nowUnixMs()
      let command = %*{"op": "prompt", "text": text, "images": images}
      if not session.commands.trySend(encodeJsonUtf8(command)):
        session.busy.store(false, moRelaxed)
        respondError(req, Http503, "Session queue is full")
        return
      respondJson(req, Http202, %*{"turnId": turnId})
    of "cancel":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      if not session.abort.isNil:
        session.abort.aborted = true
      respondJson(req, Http202, %*{"cancelled": true})
    of "events":
      if req.reqMethod != HttpGet:
        respondError(req, Http405, "Method not allowed")
        return
      await handleEvents(state, req, session)
    of "dialogs":
      if parts.len == 5:
        if req.reqMethod != HttpGet:
          respondError(req, Http405, "Method not allowed")
          return
        respondJson(req, Http200, %*{"dialogs": listDialogs(session)})
      elif parts.len == 6:
        if req.reqMethod != HttpPost:
          respondError(req, Http405, "Method not allowed")
          return
        let body = try: parseJson(req.body)
          except CatchableError:
            respondError(req, Http400, "Invalid JSON body")
            return
        var decision = body{"decision"}.getStr("").toLowerAscii()
        if decision.len == 0:
          decision = body{"optionId"}.getStr("").toLowerAscii()
        if decision notin ["allow", "deny"]:
          respondError(req, Http400, "decision must be allow or deny")
          return
        if resolveDialog(session, parts[5], decision):
          respondJson(req, Http202, %*{"resolved": true})
        else:
          respondError(req, Http404, "Unknown dialog")
      else:
        respondError(req, Http404, "Not found")
    of "goal":
      let rt = session.bundle.rt
      if parts.len == 5:
        if req.reqMethod == HttpGet:
          if rt.goalStore.isNil or not rt.goalStore.hasGoal():
            respondJson(req, Http200, %*{"goal": newJNull()})
          else:
            respondJson(req, Http200, %*{"goal": rt.goalStore.state.goalToJson()})
        elif req.reqMethod == HttpPost:
          let body = try: parseJson(req.body)
            except CatchableError:
              respondError(req, Http400, "Invalid JSON body")
              return
          let text = body{"goal"}.getStr(body{"text"}.getStr("")).strip()
          if text.len == 0:
            respondError(req, Http400, "goal is required")
          elif not rt.setGoal(text, body{"verifierModel"}.getStr("")):
            respondError(req, Http400, "Goal mode is disabled in settings.")
          else:
            respondJson(req, Http200, %*{"goal": rt.goalStore.state.goalToJson()})
        else:
          respondError(req, Http405, "Method not allowed")
      elif parts.len == 6 and req.reqMethod == HttpPost:
        if rt.goalStore.isNil or not rt.goalStore.hasGoal():
          respondError(req, Http404, "No goal is set")
        else:
          case parts[5].toLowerAscii()
          of "cancel": rt.goalStore.cancelGoal()
          of "pause": rt.goalStore.pauseGoal()
          of "resume": rt.goalStore.resumeGoal()
          else:
            respondError(req, Http404, "Unknown goal action")
            return
          respondJson(req, Http200, %*{"goal": rt.goalStore.state.goalToJson()})
      else:
        respondError(req, (if parts.len == 6: Http405 else: Http404), "Not found")
    of "messages":
      if req.reqMethod != HttpGet:
        respondError(req, Http405, "Method not allowed")
        return
      let messages = session.bundle.rt.session.buildActiveContext().messages
      var arr = newJArray()
      for message in messages:
        arr.add(message.toJson())
      respondJson(req, Http200, %*{"messages": arr})
    of "close":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      closeHttpSession(state, session)
      respondJson(req, Http202, %*{"closed": true})
    of "rewind":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          respondError(req, Http400, "Invalid JSON body")
          return
      let entryId = body{"entryId"}.getStr()
      if entryId.len == 0:
        respondError(req, Http400, "entryId is required")
        return
      let moveFiles = body{"files"}.getBool(true)
      let force = body{"force"}.getBool(false)
      let dryRun = body{"dryRun"}.getBool(false)
      let storeOpt = openFileSnapshotStore(session.bundle.rt.session)
      var result: RewindResult
      if not moveFiles or storeOpt.isNone:
        result = RewindResult(targetEntryId: entryId, dryRun: dryRun)
        if not dryRun:
          result.branchMoved = session.bundle.rt.session.branchTo(entryId)
      else:
        let plan = planRewind(session.bundle.rt.session, storeOpt.get, entryId)
        result = applyRewind(session.bundle.rt.session, storeOpt.get, plan,
          force = force, dryRun = dryRun, moveFiles = true)
      session.bundle.rt.restoreSessionState()
      respondJson(req, Http200, resultToJson(result))
    else:
      respondError(req, Http404, "Not found")
  except CatchableError as e:
    try:
      respondError(req, Http500, e.msg)
    except CatchableError:
      discard

proc parseServeOptions(args: seq[string], ok: var bool): ServeOptions =
  ok = true
  result.host = "127.0.0.1"
  result.port = 4096
  result.workspace = getCurrentDir()
  result.agentDir = getAgentDir("")
  result.maxSessions = 8
  result.token = getEnv("NI_HTTP_TOKEN")
  var i = 0
  while i < args.len:
    case args[i]
    of "--host":
      result.host = optionValue(args, i)
      result.allowRemote = result.host notin ["127.0.0.1", "localhost"]
    of "--port":
      result.port = integerOption(optionValue(args, i), "--port", 0, 65535)
    of "--token":
      result.token = optionValue(args, i)
    of "--token-file":
      result.token = readFile(optionValue(args, i)).strip()
      if result.token.len == 0:
        raise newException(CliArgumentError, "--token-file must contain a token")
    of "--workspace":
      result.workspace = resolvePathFrom(optionValue(args, i), getCurrentDir())
    of "--agent-dir":
      result.agentDir = optionValue(args, i)
    of "--model": result.modelPattern = optionValue(args, i)
    of "--provider": result.providerOverride = optionValue(args, i)
    of "--api-key": result.cliApiKey = optionValue(args, i)
    of "--security":
      result.security = some(securityOption(optionValue(args, i)))
    of "--sandbox":
      result.sandboxMode = sandboxOption(optionValue(args, i))
    of "--no-mcp": result.noMcp = true
    of "--subagents": result.subagentsEnabled = true
    of "--max-sessions":
      result.maxSessions = integerOption(optionValue(args, i), "--max-sessions", 1, high(int))
    of "-h", "--help":
      stdout.writeLine("Usage: ni serve [--host <addr>] [--port <n>] [--token <token>] " &
        "[--token-file <path>] [--workspace <dir>] [--agent-dir <dir>] [--model <name>] " &
        "[--provider <name>] [--api-key <key>] [--security <mode>] [--sandbox <mode>] " &
        "[--no-mcp] [--subagents] [--max-sessions <n>]")
      ok = false
      return
    else:
      raise newException(CliArgumentError, "Unknown serve option: " & args[i])
    inc i
  if result.token.len == 0:
    result.token = randomToken()

proc runServer*(opts: ServeOptions): int =
  let server = newAsyncHttpServer(maxBody = 8 * 1024 * 1024)
  server.listen(Port(opts.port), opts.host)
  let state = ServeState(opts: opts, sessions: initTable[string, HttpSession](),
    server: server)
  stderr.writeLine("Ni HTTP API listening on http://" & opts.host & ":" &
    $server.getPort() & " (token required)")
  stderr.writeLine("Token: " & opts.token)
  try:
    waitFor (proc() {.async.} =
      while not state.stop.load(moRelaxed):
        try:
          if server.shouldAcceptRequest():
            await server.acceptRequest(proc(req: Request): Future[void] {.gcsafe.} =
              {.cast(gcsafe).}: handleRequest(state, req))
          else:
            await sleepAsync(20)
        except CatchableError:
          if state.stop.load(moRelaxed):
            break
          await sleepAsync(20)
      for session in state.sessions.values:
        if not session.abort.isNil:
          session.abort.aborted = true
        discard session.commands.trySend("{\"op\":\"close\"}")
      for session in state.sessions.values:
        joinThread(session.thread)
      server.close()
    )()
  finally:
    server.close()
  0

proc runServeSubcommand*(args: seq[string]): int =
  var ok = true
  let opts = parseServeOptions(args, ok)
  if not ok:
    return 0
  runServer(opts)
