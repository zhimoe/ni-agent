# Local HTTP API + SSE. One worker thread per session; the async loop only routes.

import std/[asynchttpserver, asyncdispatch, asyncnet, atomics, httpcore, json, locks,
            net, options, os, strutils, sysrand, tables, times]
import ./[types, config, trust, provider, session, agent, runtime_factory, event_json,
          state_json, release_info, rewind, utf8, cli_options, session_ops]

const
  SseHistoryLimit* = 512
  SseSubscriberQueueSize* = 256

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

  SseSubscriber = object
    channel: Channel[string]
    overflowed: Atomic[bool]
    droppedCount: Atomic[int]
    lastDroppedId: Atomic[int]

  WorkerReply = object
    status: int
    body: string

  WorkerRequest = object
    op: string
    payload: string
    reply: ptr Channel[WorkerReply]

  SessionMetadata = object
    modelId: string
    modelProvider: string
    thinkingLevel: string
    messageCount: int
    sessionPath: string
    goalJson: string

  HttpSession = ref object
    id: string
    cwd: string
    bundle: RuntimeBundle
    commands: Channel[WorkerRequest]
    abort: AbortFlag
    busy: Atomic[bool]
    closed: Atomic[bool]
    metaLock: Lock
    meta: SessionMetadata
    subscribers: seq[ptr SseSubscriber]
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

proc respondRawJson(req: Request, code: HttpCode, body: string) =
  discard req.respond(code, body,
    newHttpHeaders({"Content-Type": "application/json"}))

proc respondError(req: Request, code: HttpCode, message: string) =
  respondJson(req, code, %*{"error": message})

proc statusForOpError(kind: SessionOpErrorKind): int =
  case kind
  of soekNone: 200
  of soekInvalidArgs, soekUnavailable: 400
  of soekNotFound: 404
  of soekConflict: 409
  of soekIoError, soekInternal: 500

proc replyOk(node: JsonNode, status = 200): WorkerReply =
  WorkerReply(status: status, body: encodeJsonUtf8(node))

proc replyErr(status: int, message: string): WorkerReply =
  WorkerReply(status: status, body: encodeJsonUtf8(%*{"error": message}))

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

proc refreshSessionMeta(session: HttpSession) =
  ## Must be called only before worker start or from the owning worker thread.
  let rt = session.bundle.rt
  let modelId = rt.currentModel.id
  let modelProvider = rt.currentModel.provider
  let thinking = $rt.thinkingLevel
  let msgCount = rt.session.entries.len
  let sessionPath = rt.session.filePath
  let goalJson = encodeJsonUtf8(%*{"goal": opGetGoal(rt)})
  acquire(session.metaLock)
  session.meta = SessionMetadata(
    modelId: modelId,
    modelProvider: modelProvider,
    thinkingLevel: thinking,
    messageCount: msgCount,
    sessionPath: sessionPath,
    goalJson: goalJson
  )
  release(session.metaLock)

proc publish(session: HttpSession, payload: string) =
  acquire(session.subscribersLock)
  inc session.eventSeq
  let eventId = session.eventSeq
  let framed = $eventId & "\t" & payload
  session.eventHistory.add((eventId, payload))
  if session.eventHistory.len > SseHistoryLimit:
    session.eventHistory.delete(0)
  for sub in session.subscribers:
    if not sub.channel.trySend(framed):
      sub.overflowed.store(true, moRelease)
      discard sub.droppedCount.fetchAdd(1, moRelaxed)
      sub.lastDroppedId.store(eventId, moRelease)
  release(session.subscribersLock)

proc subscribe(session: HttpSession, lastEventId: Option[int]): tuple[
    subscriber: ptr SseSubscriber,
    replay: seq[string],
    historyGap: bool,
    oldestAvailableId: int,
    latestEventId: int] =
  let sub = cast[ptr SseSubscriber](allocShared0(sizeof(SseSubscriber)))
  sub.channel.open(SseSubscriberQueueSize)
  sub.overflowed.store(false, moRelaxed)
  sub.droppedCount.store(0, moRelaxed)
  sub.lastDroppedId.store(0, moRelaxed)
  acquire(session.subscribersLock)
  session.subscribers.add(sub)
  result.latestEventId = session.eventSeq
  if session.eventHistory.len > 0:
    result.oldestAvailableId = session.eventHistory[0].id
  if lastEventId.isSome:
    let requested = lastEventId.get
    if session.eventHistory.len > 0 and requested < session.eventHistory[0].id - 1:
      result.historyGap = true
    elif session.eventHistory.len == 0 and requested < session.eventSeq:
      result.historyGap = true
    for item in session.eventHistory:
      if item.id > requested:
        result.replay.add($item.id & "\t" & item.payload)
  release(session.subscribersLock)
  result.subscriber = sub

proc unsubscribe(session: HttpSession, sub: ptr SseSubscriber) =
  acquire(session.subscribersLock)
  for i, item in session.subscribers:
    if item == sub:
      session.subscribers.delete(i)
      break
  release(session.subscribersLock)
  sub.channel.close()
  deallocShared(sub)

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
  if session.closed.load(moAcquire):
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
      if session.closed.load(moAcquire):
        return pdDeny
      if session.abort.aborted:
        return pdDeny
      sleep(20)
    pdDeny
  finally:
    removeDialog(session, id, channel)
    channel[].close()
    deallocShared(channel)

proc sendWorkerReply(req: WorkerRequest, reply: WorkerReply) =
  if not req.reply.isNil:
    discard req.reply[].trySend(reply)

proc httpSessionWorker(session: HttpSession) {.thread, gcsafe.} =
  try:
    while true:
      let req = session.commands.recv()
      if req.op.len == 0 or req.op == "close":
        sendWorkerReply(req, replyOk(%*{"closed": true}, 202))
        break
      let payload =
        if req.payload.len > 0:
          try: parseJson(req.payload)
          except CatchableError: newJObject()
        else:
          newJObject()

      case req.op
      of "prompt":
        session.busy.store(true, moRelease)
        let emit = proc(record: JsonNode) =
          publish(session, encodeJsonUtf8(record))
        let baseOnEvent = makeJsonEventPrinter(emit)
        let onEvent = proc(ev: AgentEvent) =
          baseOnEvent(ev)
          if ev.kind in {aekMessage, aekRunEnd}:
            {.cast(gcsafe).}: refreshSessionMeta(session)
        var images: seq[ContentBlock] = @[]
        let imageNodes = payload{"images"}
        if not imageNodes.isNil and imageNodes.kind == JArray:
          for item in imageNodes.items:
            let data = item{"data"}.getStr()
            if data.len > 0:
              images.add(imageBlock(data, item{"mimeType"}.getStr("image/png")))
        try:
          {.cast(gcsafe).}:
            discard session.bundle.rt.runPrompt(payload{"text"}.getStr(),
              extraImages = images, onEvent = onEvent,
              abort = session.abort, literalPrompt = true)
            refreshSessionMeta(session)
        except CatchableError as e:
          publish(session, encodeJsonUtf8(%*{"type": "error", "message": e.msg}))
        finally:
          session.busy.store(false, moRelease)

      of "compact":
        session.busy.store(true, moRelease)
        let emit = proc(record: JsonNode) =
          publish(session, encodeJsonUtf8(record))
        let onEvent = makeJsonEventPrinter(emit)
        try:
          {.cast(gcsafe).}:
            let res = opCompactSession(session.bundle.rt,
              customInstructions = payload{"customInstructions"}.getStr(""),
              onEvent = onEvent, abort = session.abort)
            refreshSessionMeta(session)
            if res.ok:
              sendWorkerReply(req, replyOk(res.value))
            else:
              sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))
        except CatchableError as e:
          publish(session, encodeJsonUtf8(%*{"type": "error", "message": e.msg}))
          sendWorkerReply(req, replyErr(500, e.msg))
        finally:
          session.busy.store(false, moRelease)

      of "messages":
        {.cast(gcsafe).}:
          let arr = opGetMessages(session.bundle.rt, includeSystem = false)
          sendWorkerReply(req, replyOk(%*{"messages": arr}))

      of "tree":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(opGetTree(session.bundle.rt)))

      of "stats":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(opGetSessionStats(session.bundle.rt)))

      of "set_model":
        {.cast(gcsafe).}:
          let providerId = payload{"provider"}.getStr("")
          let modelId = payload{"modelId"}.getStr(payload{"model"}.getStr(""))
          let res = opSetModel(session.bundle.rt, providerId, modelId,
            allowPatternFallback = true)
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{
              "model": modelToRpcJson(res.value),
              "thinkingLevel": $session.bundle.rt.thinkingLevel
            }))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "set_thinking":
        {.cast(gcsafe).}:
          let res = opSetThinkingLevel(session.bundle.rt, payload{"level"}.getStr(""), strict = true)
          if res.ok:
            refreshSessionMeta(session)
            sendWorkerReply(req, replyOk(%*{"level": $res.value}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "goal_get":
        {.cast(gcsafe).}:
          sendWorkerReply(req, replyOk(%*{"goal": opGetGoal(session.bundle.rt)}))

      of "goal_set":
        {.cast(gcsafe).}:
          let text = payload{"goal"}.getStr(payload{"text"}.getStr(""))
          let verifier = payload{"verifierModel"}.getStr("")
          let res = opSetGoal(session.bundle.rt, text, verifier)
          refreshSessionMeta(session)
          if res.ok:
            sendWorkerReply(req, replyOk(%*{"goal": res.value}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "goal_action":
        {.cast(gcsafe).}:
          let action = payload{"action"}.getStr("")
          let res = opUpdateGoal(session.bundle.rt, action)
          refreshSessionMeta(session)
          if res.ok:
            sendWorkerReply(req, replyOk(%*{"goal": res.value}))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "rewind":
        {.cast(gcsafe).}:
          let entryId = payload{"entryId"}.getStr("")
          let moveFiles = payload{"files"}.getBool(true)
          let force = payload{"force"}.getBool(false)
          let dryRun = payload{"dryRun"}.getBool(false)
          let res = opRewindSession(session.bundle.rt, entryId,
            moveFiles = moveFiles, force = force, dryRun = dryRun)
          refreshSessionMeta(session)
          if res.ok:
            sendWorkerReply(req, replyOk(resultToJson(res.value)))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "rewind_plan":
        {.cast(gcsafe).}:
          let entryId = payload{"entryId"}.getStr("")
          let res = opGetRewindPlan(session.bundle.rt, entryId)
          if res.ok:
            sendWorkerReply(req, replyOk(planToJson(res.value)))
          else:
            sendWorkerReply(req, replyErr(statusForOpError(res.errorKind), res.error))

      of "rewind_journal_get":
        {.cast(gcsafe).}:
          let info = opGetRewindJournal(session.bundle.rt)
          sendWorkerReply(req, replyOk(journalInfoToJson(info)))

      of "rewind_journal_clear":
        {.cast(gcsafe).}:
          let cleared = opClearRewindJournal(session.bundle.rt)
          sendWorkerReply(req, replyOk(%*{"cleared": cleared}))

      of "fork_file":
        {.cast(gcsafe).}:
          let entryId = payload{"entryId"}.getStr("")
          let before = payload{"before"}.getBool(false)
          if entryId.len > 0 and not session.bundle.rt.session.indexById.hasKey(entryId):
            sendWorkerReply(req, replyErr(404, "Unknown session entry: " & entryId))
          else:
            try:
              let forked = session.bundle.rt.session.forkSessionAtEntry(
                entryId, session.bundle.rt.sessionsRoot, before = before)
              let forkedPath = forked.filePath
              let forkedId = forked.id
              forked.close()
              sendWorkerReply(req, replyOk(%*{"sessionId": forkedId, "sessionPath": forkedPath}))
            except CatchableError as e:
              sendWorkerReply(req, replyErr(500, e.msg))

      else:
        sendWorkerReply(req, replyErr(400, "Unknown worker operation: " & req.op))
  finally:
    # Drain any queued requests that were still waiting on replies before marking closed.
    while true:
      let (available, pending) = session.commands.tryRecv()
      if not available:
        break
      sendWorkerReply(pending, replyErr(410, "Session is closing"))
    {.cast(gcsafe).}: session.bundle.close()
    session.closed.store(true, moRelease)

proc callWorker(session: HttpSession, op: string, payload: JsonNode = newJObject(),
                requireIdle = false): Future[WorkerReply] {.async.} =
  if session.closed.load(moAcquire):
    return replyErr(410, "Session is closed")
  if requireIdle and session.busy.load(moAcquire):
    return replyErr(409, "Session is busy")
  let replyCh = cast[ptr Channel[WorkerReply]](allocShared0(sizeof(Channel[WorkerReply])))
  replyCh[].open(1)
  let req = WorkerRequest(op: op, payload: encodeJsonUtf8(payload), reply: replyCh)
  if not session.commands.trySend(req):
    replyCh[].close()
    deallocShared(replyCh)
    return replyErr(503, "Session queue is full")
  while true:
    let (available, reply) = replyCh[].tryRecv()
    if available:
      replyCh[].close()
      deallocShared(replyCh)
      return reply
    if session.closed.load(moAcquire):
      let (finalAvail, finalReply) = replyCh[].tryRecv()
      replyCh[].close()
      deallocShared(replyCh)
      if finalAvail:
        return finalReply
      return replyErr(410, "Session is closed")
    await sleepAsync(5)

proc buildHttpSession(state: ServeState, cwd: string, existingSessionPath = ""): HttpSession =
  if not dirExists(cwd):
    raise newException(IOError, "Working directory does not exist: " & cwd)
  if state.opts.workspace.len > 0 and not isPathWithinDir(state.opts.workspace, cwd):
    raise newException(IOError, "cwd is outside the allowed workspace")
  let preCfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = false, loadContext = false)
  let trusted = resolveProjectTrust(cwd, state.opts.agentDir, preCfg.settings.defaultProjectTrust)
  let cfg = loadConfigBundle(cwd, state.opts.agentDir, projectTrusted = trusted, loadContext = true)
  let session =
    if existingSessionPath.len > 0:
      loadSessionFile(existingSessionPath, persist = true)
    else:
      newSessionManager(cwd, resolveSessionsRoot(cfg, ""), persist = true)
  let httpSession = HttpSession(cwd: cwd, abort: newAbortFlag())
  httpSession.commands.open(32)
  initLock(httpSession.metaLock)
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
  refreshSessionMeta(httpSession)
  createThread(httpSession.thread, httpSessionWorker, httpSession)
  result = httpSession

proc sessionDescriptor(session: HttpSession): JsonNode =
  acquire(session.metaLock)
  let m = session.meta
  release(session.metaLock)
  %*{
    "sessionId": session.id,
    "cwd": session.cwd,
    "model": m.modelId,
    "modelProvider": m.modelProvider,
    "thinkingLevel": m.thinkingLevel,
    "busy": session.busy.load(moAcquire),
    "messageCount": m.messageCount,
    "sessionPath": m.sessionPath
  }

proc findSession(state: ServeState, id: string): HttpSession =
  state.sessions.getOrDefault(id)

proc closeHttpSession(state: ServeState, session: HttpSession) =
  if session.isNil:
    return
  if not session.closed.load(moAcquire):
    session.abort.aborted = true
    discard session.commands.trySend(WorkerRequest(op: "close"))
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
    if subscription.historyGap:
      let resync = encodeJsonUtf8(%*{
        "type": "resync_required",
        "reason": "history_truncated",
        "requestedLastEventId": lastEventId.get,
        "oldestAvailableId": subscription.oldestAvailableId,
        "latestEventId": subscription.latestEventId
      })
      try:
        await req.client.send("id: " & $subscription.latestEventId & "\ndata: " & resync & "\n\n")
      except CatchableError:
        return
    for framed in subscription.replay:
      let tab = framed.find('\t')
      if tab < 0:
        continue
      try:
        await req.client.send("id: " & framed[0 ..< tab] & "\ndata: " &
          framed[tab + 1 .. ^1] & "\n\n")
      except CatchableError:
        return
    while not state.stop.load(moAcquire) and not session.closed.load(moAcquire):
      if subscription.subscriber.overflowed.exchange(false, moAcquireRelease):
        let dropped = subscription.subscriber.droppedCount.exchange(0, moRelaxed)
        let latest = subscription.subscriber.lastDroppedId.load(moAcquire)
        let resync = encodeJsonUtf8(%*{
          "type": "resync_required",
          "reason": "queue_overflow",
          "droppedCount": dropped,
          "latestEventId": latest
        })
        try:
          await req.client.send("id: " & $latest & "\ndata: " & resync & "\n\n")
        except CatchableError:
          break
      let (available, framed) = subscription.subscriber.channel.tryRecv()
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
    unsubscribe(session, subscription.subscriber)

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
      let preCfg = loadConfigBundle(state.opts.workspace, state.opts.agentDir,
        projectTrusted = false, loadContext = false)
      let trusted = resolveProjectTrust(state.opts.workspace, state.opts.agentDir,
        preCfg.settings.defaultProjectTrust)
      let cfg = loadConfigBundle(state.opts.workspace, state.opts.agentDir,
        projectTrusted = trusted, loadContext = false)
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
      state.stop.store(true, moRelease)
      await req.respond(Http202, encodeJsonUtf8(%*{"stopping": true}),
        newHttpHeaders({"Content-Type": "application/json"}))
      try:
        state.server.close()
      except CatchableError:
        discard
      return

    let parts = path.split('/')
    # /v1/sessions/{id}[/action[/sub]]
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
      if session.busy.load(moAcquire):
        respondError(req, Http409, "Session is busy")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          respondError(req, Http400, "Invalid JSON body")
          return
      var text = body{"text"}.getStr()
      if text.strip().len == 0:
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
      session.abort.aborted = false
      session.busy.store(true, moRelease)
      let command = %*{"text": text, "images": images}
      if not session.commands.trySend(WorkerRequest(op: "prompt", payload: encodeJsonUtf8(command))):
        session.busy.store(false, moRelease)
        respondError(req, Http503, "Session queue is full")
        return
      respondJson(req, Http202, %*{"turnId": turnId})
    of "cancel":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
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
      if parts.len == 5:
        if req.reqMethod == HttpGet:
          if session.busy.load(moAcquire):
            acquire(session.metaLock)
            let goalBody = session.meta.goalJson
            release(session.metaLock)
            respondRawJson(req, Http200, goalBody)
          else:
            let reply = await callWorker(session, "goal_get")
            respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpPost:
          let body = try: parseJson(req.body)
            except CatchableError:
              respondError(req, Http400, "Invalid JSON body")
              return
          let reply = await callWorker(session, "goal_set", body, requireIdle = true)
          respondRawJson(req, HttpCode(reply.status), reply.body)
        else:
          respondError(req, Http405, "Method not allowed")
      elif parts.len == 6 and req.reqMethod == HttpPost:
        let reply = await callWorker(session, "goal_action", %*{"action": parts[5]}, requireIdle = true)
        respondRawJson(req, HttpCode(reply.status), reply.body)
      else:
        respondError(req, (if parts.len == 6: Http405 else: Http404), "Not found")
    of "messages":
      if req.reqMethod != HttpGet:
        respondError(req, Http405, "Method not allowed")
        return
      let reply = await callWorker(session, "messages", requireIdle = true)
      respondRawJson(req, HttpCode(reply.status), reply.body)
    of "tree":
      if req.reqMethod != HttpGet:
        respondError(req, Http405, "Method not allowed")
        return
      let reply = await callWorker(session, "tree", requireIdle = true)
      respondRawJson(req, HttpCode(reply.status), reply.body)
    of "stats":
      if req.reqMethod != HttpGet:
        respondError(req, Http405, "Method not allowed")
        return
      let reply = await callWorker(session, "stats", requireIdle = true)
      respondRawJson(req, HttpCode(reply.status), reply.body)
    of "model":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, "set_model", body, requireIdle = true)
      respondRawJson(req, HttpCode(reply.status), reply.body)
    of "thinking":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      let body = try: parseJson(req.body)
        except CatchableError:
          respondError(req, Http400, "Invalid JSON body")
          return
      let reply = await callWorker(session, "set_thinking", body, requireIdle = true)
      respondRawJson(req, HttpCode(reply.status), reply.body)
    of "compact":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      let body = if req.body.strip().len == 0: newJObject()
        else:
          try: parseJson(req.body)
          except CatchableError:
            respondError(req, Http400, "Invalid JSON body")
            return
      session.abort.aborted = false
      let reply = await callWorker(session, "compact", body, requireIdle = true)
      respondRawJson(req, HttpCode(reply.status), reply.body)
    of "fork":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      if state.sessions.len >= state.opts.maxSessions:
        respondError(req, Http429, "Too many sessions")
        return
      let body = if req.body.strip().len == 0: newJObject()
        else:
          try: parseJson(req.body)
          except CatchableError:
            respondError(req, Http400, "Invalid JSON body")
            return
      let reply = await callWorker(session, "fork_file", body, requireIdle = true)
      if reply.status != 200:
        respondRawJson(req, HttpCode(reply.status), reply.body)
        return
      let info = parseJson(reply.body)
      let forkedPath = info{"sessionPath"}.getStr("")
      try:
        let forkedSession = buildHttpSession(state, session.cwd, existingSessionPath = forkedPath)
        state.sessions[forkedSession.id] = forkedSession
        respondJson(req, Http201, sessionDescriptor(forkedSession))
      except CatchableError as e:
        respondError(req, Http500, e.msg)
    of "close":
      if req.reqMethod != HttpPost:
        respondError(req, Http405, "Method not allowed")
        return
      closeHttpSession(state, session)
      respondJson(req, Http202, %*{"closed": true})
    of "rewind":
      if parts.len == 5:
        if req.reqMethod != HttpPost:
          respondError(req, Http405, "Method not allowed")
          return
        let body = try: parseJson(req.body)
          except CatchableError:
            respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, "rewind", body, requireIdle = true)
        respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and parts[5] == "plan":
        if req.reqMethod != HttpPost:
          respondError(req, Http405, "Method not allowed")
          return
        let body = try: parseJson(req.body)
          except CatchableError:
            respondError(req, Http400, "Invalid JSON body")
            return
        let reply = await callWorker(session, "rewind_plan", body, requireIdle = true)
        respondRawJson(req, HttpCode(reply.status), reply.body)
      elif parts.len == 6 and parts[5] == "journal":
        if req.reqMethod == HttpGet:
          let reply = await callWorker(session, "rewind_journal_get", requireIdle = true)
          respondRawJson(req, HttpCode(reply.status), reply.body)
        elif req.reqMethod == HttpDelete:
          let reply = await callWorker(session, "rewind_journal_clear", requireIdle = true)
          respondRawJson(req, HttpCode(reply.status), reply.body)
        else:
          respondError(req, Http405, "Method not allowed")
      else:
        respondError(req, Http404, "Not found")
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
      while not state.stop.load(moAcquire):
        try:
          if server.shouldAcceptRequest():
            await server.acceptRequest(proc(req: Request): Future[void] {.gcsafe.} =
              {.cast(gcsafe).}: handleRequest(state, req))
          else:
            await sleepAsync(20)
        except CatchableError:
          if state.stop.load(moAcquire):
            break
          await sleepAsync(20)
      for session in state.sessions.values:
        session.abort.aborted = true
        discard session.commands.trySend(WorkerRequest(op: "close"))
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
