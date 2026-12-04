# Stable embedding facade. Do not import internal agent/session/tui modules directly.

import std/[atomics, json, locks, options, os, strutils]
import ./[types, config, trust, provider, session, agent, runtime_factory,
          rewind, session_ops]

type
  NiAgentOptions* = object
    cwd*, agentDir*: string
    projectTrusted*: bool
    model*, provider*, apiKey*: string
    thinking*: Option[ThinkingLevel]
    tools*: seq[string]
    security*: Option[SecurityMode]
    sandbox*: SandboxMode
    sessionPath*: string
    resume*: bool
    persist*: bool
    maxTurns*: int
    subagents*: bool
    noMcp*: bool
    transport*: HttpStreamTransport

  NiEventKind* = enum
    nieTextDelta
    nieThinkingDelta
    nieToolStart
    nieToolUpdate
    nieToolEnd
    nieUsage
    nieNotice
    nieCompaction
    nieRunEnd
    nieError

  NiEvent* = object
    kind*: NiEventKind
    text*: string
    toolName*: string
    toolArgs*: JsonNode
    usage*: Usage
    isError*: bool
    stopReason*: StopReason
    turns*: int

  NiEventCallback* = proc(ev: NiEvent) {.closure.}

  OwnedLock = object
    raw: Lock
    initialized: bool

  NiAgent* = ref object
    stateLock: OwnedLock
    bundle: RuntimeBundle
    currentAbort: AbortFlag
    busy: bool
    closed: Atomic[bool]

proc `=destroy`(l: OwnedLock) =
  if l.initialized:
    var raw = l.raw
    deinitLock(raw)

proc `=copy`(dest: var OwnedLock, src: OwnedLock) {.error.}

proc initOwnedLock(l: var OwnedLock) =
  initLock(l.raw)
  l.initialized = true

proc isClosed(a: NiAgent): bool {.inline.} =
  a.isNil or a.closed.load(moAcquire)

proc mapEvent(ev: AgentEvent): Option[NiEvent] =
  case ev.kind
  of aekStream:
    case ev.streamEvent.kind
    of sekTextDelta:
      some(NiEvent(kind: nieTextDelta, text: ev.streamEvent.textDelta))
    of sekThinkingDelta:
      some(NiEvent(kind: nieThinkingDelta, text: ev.streamEvent.thinkingDelta))
    of sekError:
      some(NiEvent(kind: nieError, text: ev.streamEvent.errorMsg, isError: true))
    else:
      none(NiEvent)
  of aekToolStart:
    some(NiEvent(kind: nieToolStart, toolName: ev.toolName, toolArgs: ev.toolArgs))
  of aekToolUpdate:
    some(NiEvent(kind: nieToolUpdate, toolName: ev.updateToolName, text: ev.partialOutput))
  of aekToolEnd:
    some(NiEvent(kind: nieToolEnd, toolName: ev.endToolName,
      text: collectText(ev.toolOutput.content), isError: ev.toolOutput.isError))
  of aekAssistantEnd:
    some(NiEvent(kind: nieUsage, usage: ev.assistantMessage.usage))
  of aekCompaction:
    some(NiEvent(kind: nieCompaction, text: ev.compactionReason,
      isError: ev.compactionError.len > 0))
  of aekNotice:
    some(NiEvent(kind: nieNotice, text: ev.text))
  of aekRunEnd:
    some(NiEvent(kind: nieRunEnd, usage: ev.finalMessage.usage,
      stopReason: ev.finalMessage.stopReason, turns: ev.totalTurns,
      isError: ev.finalMessage.stopReason == srError))
  else:
    none(NiEvent)

proc newNiAgent*(opts: NiAgentOptions): NiAgent =
  ## Create an agent around a new, resumed, or supplied session.
  var cwd = opts.cwd.strip()
  if cwd.len == 0:
    cwd = getCurrentDir()
  var agentDir = opts.agentDir.strip()
  if agentDir.len == 0:
    agentDir = getAgentDir()
  let buildOptions = RuntimeBuildOptions(
    cwd: cwd,
    agentDir: agentDir,
    projectTrusted: opts.projectTrusted,
    overrides: RuntimeConfigOverrides(securityMode: opts.security),
    sandboxMode: opts.sandbox,
    modelPattern: opts.model,
    providerOverride: opts.provider,
    cliApiKey: opts.apiKey,
    thinking: opts.thinking,
    toolOverrides: (if opts.tools.len > 0: @[opts.tools] else: @[]),
    noTools: false,
    noMcp: opts.noMcp,
    subagentsEnabled: opts.subagents,
    maxTurns: opts.maxTurns,
    transport: opts.transport
  )
  let cfg = prepareConfig(buildOptions)
  let sessionsRoot = resolveSessionsRoot(cfg, "")
  var session: SessionManager
  var sessionPath = opts.sessionPath.strip()
  if sessionPath.len > 0:
    sessionPath = resolvePathFrom(sessionPath, cwd)
    if not fileExists(sessionPath):
      raise newException(IOError, "Session file not found: " & sessionPath)
    session = loadSessionFile(sessionPath, persist = opts.persist)
  elif opts.resume:
    let existing = listSessions(sessionsRoot, cwd)
    if existing.len == 0:
      raise newException(IOError, "No saved sessions for this workspace.")
    session = loadSessionFile(existing[0].filePath, persist = opts.persist)
  else:
    session = newSessionManager(cwd, sessionsRoot, persist = opts.persist)
  try:
    result = NiAgent(bundle: buildRuntimeBundle(buildOptions, session, cfg))
    result.stateLock.initOwnedLock()
  except CatchableError:
    session.close()
    raise

proc prompt*(a: NiAgent, text: string, onEvent: NiEventCallback = nil,
             abort: AbortFlag = nil): AgentMessage =
  ## Run one blocking turn. `onEvent` runs on the calling thread.
  if a.isClosed():
    raise newException(IOError, "NiAgent is closed.")
  var runBundle: RuntimeBundle
  var runAbort: AbortFlag
  acquire(a.stateLock.raw)
  if a.closed.load(moAcquire) or a.bundle.isNil:
    release(a.stateLock.raw)
    raise newException(IOError, "NiAgent is closed.")
  if a.busy:
    release(a.stateLock.raw)
    raise newException(IOError, "NiAgent already has an active turn.")
  a.busy = true
  runAbort = if abort.isNil: newAbortFlag() else: abort
  a.currentAbort = runAbort
  runBundle = a.bundle
  release(a.stateLock.raw)
  defer:
    acquire(a.stateLock.raw)
    a.busy = false
    a.currentAbort = nil
    release(a.stateLock.raw)
  let mapper = proc(ev: AgentEvent) =
    if onEvent.isNil:
      return
    let mapped = mapEvent(ev)
    if mapped.isSome:
      onEvent(mapped.get)
  runBundle.rt.runPrompt(text, onEvent = mapper, abort = runAbort, literalPrompt = true)

proc interrupt*(a: NiAgent) =
  if a.isClosed():
    return
  acquire(a.stateLock.raw)
  let ab = a.currentAbort
  release(a.stateLock.raw)
  if not ab.isNil:
    ab.aborted = true

proc close*(a: NiAgent) =
  if a.isClosed():
    return
  var toClose: RuntimeBundle = nil
  var waitAbort: AbortFlag = nil
  acquire(a.stateLock.raw)
  if a.closed.load(moAcquire):
    release(a.stateLock.raw)
    return
  if a.busy:
    waitAbort = a.currentAbort
    release(a.stateLock.raw)
    if not waitAbort.isNil:
      waitAbort.aborted = true
    # Wait briefly for an active prompt to unwind before releasing its bundle.
    for _ in 0 ..< 500:
      acquire(a.stateLock.raw)
      let stillBusy = a.busy
      release(a.stateLock.raw)
      if not stillBusy:
        break
      sleep(10)
    acquire(a.stateLock.raw)
    if a.closed.load(moAcquire) or a.busy:
      release(a.stateLock.raw)
      return
  a.closed.store(true, moRelease)
  toClose = a.bundle
  a.bundle = nil
  release(a.stateLock.raw)
  if not toClose.isNil:
    toClose.close()

proc sessionId*(a: NiAgent): string =
  if a.isClosed(): "" else: a.bundle.rt.session.id

proc sessionPath*(a: NiAgent): string =
  if a.isClosed(): "" else: a.bundle.rt.session.filePath

proc loadSession*(a: NiAgent, path: string) =
  ## Switch to a persisted session; the previous session is closed.
  if a.isClosed():
    raise newException(IOError, "NiAgent is closed.")
  let resolved = resolvePathFrom(path, a.bundle.cfg.cwd)
  let session = loadSessionFile(resolved, persist = a.bundle.rt.session.persist)
  a.bundle.rt.switchSession(session)

proc forkSession*(a: NiAgent, entryId: string): string =
  if a.isClosed():
    raise newException(IOError, "NiAgent is closed.")
  let res = opForkSession(a.bundle.rt, entryId)
  if not res.ok:
    raise newException(IOError, res.error)
  res.value.sessionId

proc setModel*(a: NiAgent, providerModel: string) =
  if a.isClosed():
    raise newException(IOError, "NiAgent is closed.")
  let res = opSetModel(a.bundle.rt, "", providerModel, allowPatternFallback = true)
  if not res.ok:
    raise newException(ValueError, res.error)

proc setThinking*(a: NiAgent, level: ThinkingLevel) =
  if a.isClosed():
    raise newException(IOError, "NiAgent is closed.")
  a.bundle.rt.switchThinkingLevel(clampThinkingLevel(a.bundle.rt.currentModel, level))

proc setGoal*(a: NiAgent, text: string, verifierModel = ""): bool =
  ## Arm a verified goal; the next prompt and later turns run the verifier.
  if a.isClosed():
    raise newException(IOError, "NiAgent is closed.")
  opSetGoal(a.bundle.rt, text, verifierModel).ok

proc goal*(a: NiAgent): JsonNode =
  ## Return the current goal state, or JSON null when none is set.
  if a.isClosed():
    return newJNull()
  opGetGoal(a.bundle.rt)

proc cancelGoal*(a: NiAgent) =
  if not a.isClosed():
    discard opUpdateGoal(a.bundle.rt, "cancel")

proc pauseGoal*(a: NiAgent) =
  if not a.isClosed():
    discard opUpdateGoal(a.bundle.rt, "pause")

proc resumeGoal*(a: NiAgent) =
  if not a.isClosed():
    discard opUpdateGoal(a.bundle.rt, "resume")

proc listModels*(a: NiAgent): JsonNode =
  ## Return configured models in the same shape as the RPC model list.
  if a.isClosed():
    return newJArray()
  opListModelsJson(a.bundle.rt)

proc rewind*(a: NiAgent, entryId: string, files = true, force = false): RewindResult =
  ## Move the conversation branch and tracked files in this agent's session.
  if a.isClosed():
    raise newException(IOError, "NiAgent is closed.")
  let res = opRewindSession(a.bundle.rt, entryId, moveFiles = files, force = force)
  if not res.ok:
    return RewindResult(targetEntryId: entryId, errorMessage: res.error)
  res.value
