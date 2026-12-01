# Stable embedding facade. Do not import internal agent/session/tui modules directly.

import std/[json, options, os, strutils]
import ./[types, config, trust, provider, session, agent, runtime_factory,
          state_json, file_snapshots, rewind, goal]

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

  NiAgent* = ref object
    bundle: RuntimeBundle
    currentAbort: AbortFlag
    busy: bool
    closed: bool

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
  except CatchableError:
    session.close()
    raise

proc prompt*(a: NiAgent, text: string, onEvent: NiEventCallback = nil,
             abort: AbortFlag = nil): AgentMessage =
  ## Run one blocking turn. `onEvent` runs on the calling thread.
  if a.isNil or a.closed:
    raise newException(IOError, "NiAgent is closed.")
  if a.busy:
    raise newException(IOError, "NiAgent already has an active turn.")
  a.busy = true
  a.currentAbort = if abort.isNil: newAbortFlag() else: abort
  defer:
    a.busy = false
    a.currentAbort = nil
  let mapper = proc(ev: AgentEvent) =
    if onEvent.isNil:
      return
    let mapped = mapEvent(ev)
    if mapped.isSome:
      onEvent(mapped.get)
  a.bundle.rt.runPrompt(text, onEvent = mapper, abort = a.currentAbort, literalPrompt = true)

proc interrupt*(a: NiAgent) =
  if not a.isNil and not a.currentAbort.isNil:
    a.currentAbort.aborted = true

proc close*(a: NiAgent) =
  if a.isNil or a.closed:
    return
  a.closed = true
  a.bundle.close()
  a.bundle = nil

proc sessionId*(a: NiAgent): string =
  if a.isNil or a.closed: "" else: a.bundle.rt.session.id

proc sessionPath*(a: NiAgent): string =
  if a.isNil or a.closed: "" else: a.bundle.rt.session.filePath

proc loadSession*(a: NiAgent, path: string) =
  ## Switch to a persisted session; the previous session is closed.
  if a.isNil or a.closed:
    raise newException(IOError, "NiAgent is closed.")
  let resolved = resolvePathFrom(path, a.bundle.cfg.cwd)
  let session = loadSessionFile(resolved, persist = a.bundle.rt.session.persist)
  a.bundle.rt.switchSession(session)

proc forkSession*(a: NiAgent, entryId: string): string =
  if a.isNil or a.closed:
    raise newException(IOError, "NiAgent is closed.")
  let forked = a.bundle.rt.session.forkSessionAtEntry(entryId, a.bundle.rt.sessionsRoot)
  a.bundle.rt.switchSession(forked)
  forked.id

proc setModel*(a: NiAgent, providerModel: string) =
  if a.isNil or a.closed:
    raise newException(IOError, "NiAgent is closed.")
  let (model, _) = a.bundle.providerRegistry.resolveModel(a.bundle.cfg, providerModel,
    "", a.bundle.rt.cliApiKey)
  a.bundle.rt.switchModel(model)

proc setThinking*(a: NiAgent, level: ThinkingLevel) =
  if a.isNil or a.closed:
    raise newException(IOError, "NiAgent is closed.")
  a.bundle.rt.switchThinkingLevel(level)

proc setGoal*(a: NiAgent, text: string, verifierModel = ""): bool =
  ## Arm a verified goal; the next prompt and later turns run the verifier.
  if a.isNil or a.closed:
    raise newException(IOError, "NiAgent is closed.")
  a.bundle.rt.setGoal(text, verifierModel)

proc goal*(a: NiAgent): JsonNode =
  ## Return the current goal state, or JSON null when none is set.
  if a.isNil or a.closed or a.bundle.rt.goalStore.isNil or
      not a.bundle.rt.goalStore.hasGoal():
    return newJNull()
  a.bundle.rt.goalStore.state.goalToJson()

proc cancelGoal*(a: NiAgent) =
  if not a.isNil and not a.closed and not a.bundle.rt.goalStore.isNil:
    a.bundle.rt.goalStore.cancelGoal()

proc pauseGoal*(a: NiAgent) =
  if not a.isNil and not a.closed and not a.bundle.rt.goalStore.isNil:
    a.bundle.rt.goalStore.pauseGoal()

proc resumeGoal*(a: NiAgent) =
  if not a.isNil and not a.closed and not a.bundle.rt.goalStore.isNil:
    a.bundle.rt.goalStore.resumeGoal()

proc listModels*(a: NiAgent): JsonNode =
  ## Return configured models in the same shape as the RPC model list.
  result = newJArray()
  if a.isNil or a.closed:
    return
  for item in a.bundle.providerRegistry.listSelectableModels(a.bundle.cfg, a.bundle.rt.cliApiKey):
    if item.configured:
      result.add(modelToRpcJson(item.model))

proc rewind*(a: NiAgent, entryId: string, files = true, force = false): RewindResult =
  ## Move the conversation branch and tracked files in this agent's session.
  if a.isNil or a.closed:
    raise newException(IOError, "NiAgent is closed.")
  let storeOpt = openFileSnapshotStore(a.bundle.rt.session)
  if not files or storeOpt.isNone:
    result = RewindResult(targetEntryId: entryId)
    result.branchMoved = a.bundle.rt.session.branchTo(entryId)
    if not result.branchMoved:
      result.errorMessage = "Could not move the session branch."
  else:
    let plan = planRewind(a.bundle.rt.session, storeOpt.get, entryId)
    result = applyRewind(a.bundle.rt.session, storeOpt.get, plan,
      force = force, moveFiles = true)
  a.bundle.rt.restoreSessionState()
