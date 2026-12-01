# Core multi-turn Agent runtime: @file expansion, context compaction, streaming LLM turns, and tool execution loop.

import std/[algorithm, base64, hashes, json, monotimes, options, os, strutils, tables, times]
import ./[types, config, trust, provider, tools, skills, mcp, session, prompt, subagents, subagent_profiles, loopguard, file_snapshots, utf8]

const MaxAgentTurnsPerRun* = 64
const EmptyReplyNudge* = "Continue the task. Your previous reply was empty; if the work is complete, briefly confirm what changed."

type
  AgentEventKind* = enum
    aekRunStart
    aekTurnStart
    aekStream
    aekMessage
    aekAssistantEnd
    aekToolStart
    aekToolUpdate
    aekToolEnd
    aekCompactionStart
    aekCompaction
    aekTurnEnd
    aekQueueUpdate
    aekNotice
    aekRunEnd

  AgentEvent* = object
    case kind*: AgentEventKind
    of aekRunStart: discard
    of aekTurnStart:
      turnIndex*: int
      modelId*: string
    of aekStream:
      streamEvent*: StreamEvent
    of aekMessage:
      observedMessage*: AgentMessage
      observedEntryId*: string
    of aekToolStart:
      toolCallId*: string
      toolName*: string
      toolArgs*: JsonNode
    of aekToolUpdate:
      updateToolCallId*: string
      updateToolName*: string
      updateToolArgs*: JsonNode
      partialOutput*: string
    of aekToolEnd:
      endToolCallId*: string
      endToolName*: string
      toolOutput*: ToolOutput
      toolDurationMs*: int64
    of aekCompactionStart, aekCompaction:
      tokensBefore*: int
      summaryText*: string
      firstKeptId*: string
      compactionReason*: string
      compactionError*: string
      compactionAborted*: bool
      estimatedTokensAfter*: int
      compactionUsage*: Usage
    of aekAssistantEnd, aekTurnEnd:
      assistantMessage*: AgentMessage
      assistantEntryId*: string
      turnToolResults*: seq[AgentMessage]
    of aekQueueUpdate:
      queuedSteering*, queuedFollowUps*: seq[string]
    of aekNotice:
      text*: string
    of aekRunEnd:
      finalMessage*: AgentMessage
      totalTurns*: int
      runMessages*: seq[AgentMessage]

  AgentEventCallback* = proc(ev: AgentEvent) {.closure.}

  QueueMode* = enum
    qmOneAtATime = "one-at-a-time"
    qmAll = "all"

  QueuedPrompt* = object
    text*: string
    images*: seq[ContentBlock]

  RuntimeConfigOverrides* = object
    noContextFiles*, noSkills*, noPromptTemplates*: bool
    systemPrompt*: Option[string]
    securityMode*: Option[SecurityMode]
    extraSkills*, extraPromptTemplates*: seq[string]

  AgentRuntime* = ref object
    cfg*: ConfigBundle
    configOverrides*: RuntimeConfigOverrides
    providerRegistry*: ProviderRegistry
    toolRegistry*: ToolRegistry
    mcpManager*: McpManager
    toolOverrides*: seq[seq[string]]
    noTools*: bool
    noMcp*: bool
    subagentsEnabled*: bool
    skills*: seq[Skill]
    promptTemplates*: seq[PromptTemplate]
    security*: SecurityPolicy
    session*: SessionManager
    sessionsRoot*: string
    currentModel*: ModelConfig
    thinkingLevel*: ThinkingLevel
    cliApiKey*: string
    cliAppendPrompts*: seq[string]
    askQuestion*: AskQuestionCallback
    maxTurnsPerRun*: Positive
    steeringQueue*: seq[QueuedPrompt]
    followUpQueue*: seq[QueuedPrompt]
    steeringMode*: QueueMode
    followUpMode*: QueueMode
    lastAssistantText*: string
    lastDiff*: string
    subagentProfiles*: seq[AgentProfile]
    subagentProfileDiagnostics*: seq[string]
    subagentManager*: SubagentManager
    agentDepth*: int
    maxAgentDepth*: int

proc loadRuntimeConfig*(cwd, agentDir: string, projectTrusted: bool,
                        overrides: RuntimeConfigOverrides): ConfigBundle =
  result = loadConfigBundle(cwd, agentDir, projectTrusted, loadContext = not overrides.noContextFiles)
  if overrides.systemPrompt.isSome:
    result.customSystemPrompt = overrides.systemPrompt.get
  if overrides.securityMode.isSome:
    result.settings.securityMode = overrides.securityMode.get

proc discoverRuntimeResources*(cfg: ConfigBundle, overrides: RuntimeConfigOverrides): tuple[
    skills: seq[Skill], templates: seq[PromptTemplate], diagnostics: seq[string]] =
  let skillPaths = if overrides.noSkills: overrides.extraSkills else: cfg.settings.skills & overrides.extraSkills
  let promptPaths = if overrides.noPromptTemplates: overrides.extraPromptTemplates
    else: cfg.settings.prompts & overrides.extraPromptTemplates
  let (skills, skillDiagnostics) = discoverSkills(cfg.cwd, cfg.agentDir, skillPaths,
    projectTrusted = cfg.projectTrusted, includeDefaults = not overrides.noSkills)
  let (templates, templateDiagnostics) = discoverPromptTemplates(cfg.cwd, cfg.agentDir, promptPaths,
    projectTrusted = cfg.projectTrusted, includeDefaults = not overrides.noPromptTemplates)
  (skills, templates, skillDiagnostics & templateDiagnostics)

# Prompt preprocessing: `/skill:<name>` expansion and `@filepath` inline file/image attachments

proc detectPromptImageMime(path: string): string =
  case splitFile(path).ext.toLowerAscii()
  of ".png": "image/png"
  of ".jpg", ".jpeg": "image/jpeg"
  of ".gif": "image/gif"
  of ".webp": "image/webp"
  else: ""

proc buildUserPromptMessage*(
  rt: AgentRuntime,
  rawPrompt: string,
  explicitFiles: openArray[string] = [],
  extraImages: openArray[ContentBlock] = []
): AgentMessage =
  ## Expand `/skill:<name>`, `/<prompt-template>`, explicit `@file` CLI args, and inline `@path` tokens into a User AgentMessage.
  var promptText = rawPrompt
  let skillExpanded = expandSkillCommand(rawPrompt, rt.skills)
  if skillExpanded.isSome:
    promptText = skillExpanded.get
  else:
    let tplExpanded = expandPromptTemplateCommand(rawPrompt, rt.promptTemplates)
    if tplExpanded.isSome:
      promptText = tplExpanded.get

  var attachmentBlocks: seq[ContentBlock] = @[]
  var attachedNotes: seq[string] = @[]

  proc attachFile(tokenPath: string): bool =
    let full = resolvePathFrom(tokenPath, rt.cfg.cwd)
    if not fileExists(full):
      return false
    let mime = detectPromptImageMime(full)
    try:
      if mime.len > 0:
        let enc = base64.encode(readFile(full))
        attachmentBlocks.add(imageBlock(enc, mime))
        attachedNotes.add("[Attached image: " & tokenPath & "]")
      else:
        let txt = stripUtf8Bom(readFile(full))
        let trunc = truncateHead(txt)
        attachedNotes.add("<file path=\"" & tokenPath.replace('\\', '/') & "\">\n" &
                          trunc.content &
                          (if trunc.truncated: "\n...[truncated]" else: "") &
                          "\n</file>")
      return true
    except CatchableError:
      return false

  for ef in explicitFiles:
    discard attachFile(ef)

  # Scan inline @path tokens (avoiding email addresses like user@example.com)
  for word in promptText.splitWhitespace():
    if word.startsWith("@") and word.len > 1:
      let candidate = word[1 .. ^1].strip(chars = {',', ';', ':', ')', ']', '"', '\''})
      if candidate.len > 0 and fileExists(resolvePathFrom(candidate, rt.cfg.cwd)):
        discard attachFile(candidate)

  var combinedText = ""
  if attachedNotes.len > 0:
    combinedText = attachedNotes.join("\n\n") & "\n\n" & promptText
  else:
    combinedText = promptText

  var allBlocks: seq[ContentBlock] = @[textBlock(combinedText)]
  for img in attachmentBlocks:
    allBlocks.add(img)
  for img in extraImages:
    allBlocks.add(img)
  newUserBlocksMessage(allBlocks)

# Token estimation & automatic/manual context compaction

proc estimateMessageTokens*(msg: AgentMessage): int =
  ## Fast heuristic (~4 chars per token) used for compaction threshold checks.
  var chars = 16
  case msg.role
  of mrSystem:
    chars += msg.systemContent.len
  of mrUser:
    for b in msg.userBlocks:
      if b.kind == ckText: chars += b.text.len
      elif b.kind == ckImage: chars += 1200
  of mrAssistant:
    for b in msg.assistantBlocks:
      case b.kind
      of ckText: chars += b.text.len
      of ckThinking: chars += b.thinking.len
      of ckToolCall: chars += b.name.len + (if b.arguments.isNil: 2 else: ($b.arguments).len)
      of ckImage: chars += 1200
  of mrToolResult:
    for b in msg.resultBlocks:
      if b.kind == ckText: chars += b.text.len
      elif b.kind == ckImage: chars += 1200
  max(1, chars div 4)

proc estimateContextTokens*(systemPrompt: string, messages: openArray[AgentMessage]): int =
  result = max(1, systemPrompt.len div 4)
  for m in messages:
    result += estimateMessageTokens(m)

proc renderTranscriptForSummary(entries: openArray[SessionEntry]): string =
  var parts: seq[string] = @[]
  for e in entries:
    if e.kind != sekMessage:
      continue
    let m = e.message
    case m.role
    of mrUser:
      parts.add("[User]\n" & collectText(m.userBlocks))
    of mrAssistant:
      let txt = collectText(m.assistantBlocks)
      let tcs = collectToolCalls(m.assistantBlocks)
      var line = "[Assistant]"
      if txt.len > 0: line.add("\n" & txt)
      for tc in tcs:
        line.add("\nTool call: " & tc.name & "(" & (if tc.arguments.isNil: "{}" else: $tc.arguments) & ")")
      parts.add(line)
    of mrToolResult:
      var r = collectText(m.resultBlocks)
      if r.len > 2000:
        r = r[0 ..< utf8BoundaryBefore(r, 2000)] & "\n...[truncated for summary]"
      parts.add("[ToolResult " & m.toolName & (if m.isError: " ERROR" else: "") & "]\n" & r)
    of mrSystem:
      discard
  parts.join("\n\n")

proc runtimeSystemPrompt*(rt: AgentRuntime): string =
  buildSystemPrompt(PromptBuildInput(
    cwd: rt.cfg.cwd,
    customSystemPrompt: rt.cfg.customSystemPrompt,
    appendSystemPrompt: rt.cfg.appendSystemPrompt,
    cliAppendPrompts: rt.cliAppendPrompts,
    contextFiles: rt.cfg.contextFiles,
    toolRegistry: rt.toolRegistry,
    skills: rt.skills,
    mcpManager: rt.mcpManager
  ))

proc promptIdentityHash*(rt: AgentRuntime): string =
  ## Hash everything that forms the provider cache prefix: system prompt and
  ## the direct tool schemas. Sorting schemas keeps the hash stable across
  ## process starts even if registration order changes.
  var schemas = rt.toolRegistry.declaredToolSchemas()
  schemas.sort(proc(a, b: ToolSchemaDef): int = cmp(a.name, b.name))
  var h: Hash = hash(rt.runtimeSystemPrompt())
  for schema in schemas:
    h = h !& hash(schema.name) !& hash(schema.description)
    h = h !& hash(if schema.parameters.isNil: "" else: $schema.parameters)
  $h

proc compactSession*(rt: AgentRuntime, force = false, onEvent: AgentEventCallback = nil,
                     abort: AbortFlag = nil, overflow = false, customInstructions = ""): Option[string] =
  ## Summarize older context, keeping each assistant call and its tool results together.
  let (activeMsgs, _, _) = rt.session.buildActiveContext()
  if activeMsgs.len < 2 or (not force and not rt.cfg.settings.compaction.enabled):
    return none(string)

  let estTokens = estimateContextTokens(rt.runtimeSystemPrompt(), activeMsgs)
  let threshold = max(8_000, rt.currentModel.contextWindow - rt.cfg.settings.compaction.reserveTokens)
  if not force and not overflow and estTokens < threshold:
    return none(string)

  let branch = rt.session.activeBranchEntries()
  var firstActive = 0
  var priorSummary = ""
  for i in countdown(branch.high, 0):
    if branch[i].kind == sekCompaction:
      let previous = branch[i]
      priorSummary = previous.summary
      firstActive = i + 1
      if previous.firstKeptEntryId != previous.id:
        for j in 0 ..< i:
          if branch[j].id == previous.firstKeptEntryId:
            firstActive = j
            break
      break

  var entries: seq[SessionEntry]
  var starts: seq[int]
  for i in firstActive ..< branch.len:
    let entry = branch[i]
    if entry.kind != sekMessage or entry.message.role == mrSystem:
      continue
    if entry.message.role != mrToolResult:
      starts.add(entries.len)
    entries.add(entry)
  if starts.len < 2:
    return none(string)
  let keepBudget = if force: min(4000, rt.cfg.settings.compaction.keepRecentTokens)
    elif overflow: min(rt.cfg.settings.compaction.keepRecentTokens, max(1, estTokens div 4))
    else: rt.cfg.settings.compaction.keepRecentTokens
  var splitIdx = starts[^1]
  var keptTokens = 0
  var boundary = entries.len
  for group in countdown(starts.high, (if force or overflow: 1 else: 0)):
    let start = starts[group]
    var tokens = 0
    for i in start ..< boundary:
      tokens += estimateMessageTokens(entries[i].message)
    if group < starts.high and keptTokens + tokens > keepBudget:
      break
    keptTokens += tokens
    splitIdx = start
    boundary = start
  if splitIdx == 0:
    return none(string)
  var transcript = renderTranscriptForSummary(entries[0 ..< splitIdx])
  if priorSummary.len > 0:
    transcript = "[Earlier summary]\n" & priorSummary & "\n\n" & transcript
  if transcript.strip().len == 0:
    return none(string)

  let reason = if overflow: "overflow" elif force: "manual" else: "threshold"
  if not onEvent.isNil:
    onEvent(AgentEvent(kind: aekCompactionStart, compactionReason: reason))
  let extra = if customInstructions.len > 0: "\n\nUser summary instructions:\n" & customInstructions else: ""
  let summaryPrompt = "Summarize the following coding session history concisely so another turn can continue seamlessly. Preserve: (1) user goals & constraints, (2) exact file paths read/modified and key decisions, (3) current progress, errors, and remaining next steps." & extra & "\n\n<transcript>\n" & transcript & "\n</transcript>"
  let resp = rt.providerRegistry.streamCompletion(
    cfg = rt.cfg,
    model = rt.currentModel,
    systemPrompt = "You summarize coding agent transcripts accurately and concisely.",
    messages = @[newUserMessage(summaryPrompt)],
    tools = @[],
    thinkingLevel = tlOff,
    cliApiKey = rt.cliApiKey,
    onEvent = nil,
    abort = abort
  )
  let summaryText = collectText(resp.assistantBlocks).strip()
  if resp.stopReason in {srError, srAborted, srLength} or summaryText.len == 0:
    if not onEvent.isNil:
      onEvent(AgentEvent(kind: aekCompaction, compactionReason: reason, compactionAborted: resp.stopReason == srAborted,
        compactionError: resp.errorMessage))
    return none(string)

  let firstKeptId = entries[splitIdx].id
  discard rt.session.appendCompaction(summaryText, firstKeptId, estTokens)
  if not onEvent.isNil:
    let (kept, _, _) = rt.session.buildActiveContext()
    onEvent(AgentEvent(kind: aekCompaction, tokensBefore: estTokens, summaryText: summaryText,
      firstKeptId: firstKeptId, compactionReason: reason,
      estimatedTokensAfter: estimateContextTokens(rt.runtimeSystemPrompt(), kept), compactionUsage: resp.usage))
  some(summaryText)

proc contextOverflow(msg: AgentMessage): bool =
  if msg.stopReason == srLength:
    return true
  if msg.stopReason != srError:
    return false
  let detail = msg.errorMessage.toLowerAscii()
  for phrase in ["context_length_exceeded", "context window", "context length", "context limit",
                 "prompt is too long", "input is too long", "too many input tokens", "input token count", "context overflow"]:
    if phrase in detail:
      return true
  false

# Main Agent Run Loop

proc restoreSessionState*(rt: AgentRuntime, keepModel = false, keepThinking = false) =
  let (_, selectedModel, selectedThinking) = rt.session.buildActiveContext()
  var savedModel = selectedModel
  var savedThinking = selectedThinking
  rt.lastAssistantText = ""
  rt.lastDiff = ""
  let entries = rt.session.activeBranchEntries()
  for i in countdown(entries.high, 0):
    if entries[i].kind != sekMessage: continue
    let msg = entries[i].message
    if msg.role == mrAssistant:
      if savedModel.isNone and msg.provider.len > 0 and msg.model.len > 0:
        savedModel = some((provider: msg.provider, modelId: msg.model))
      if savedThinking.isNone and msg.model.len > 0:
        savedThinking = some(msg.thinkingLevel)
      if rt.lastAssistantText.len == 0:
        rt.lastAssistantText = collectText(msg.assistantBlocks)
    elif msg.role == mrToolResult and rt.lastDiff.len == 0:
      rt.lastDiff = msg.diff
  if not keepModel and savedModel.isSome:
    let (provider, id) = savedModel.get
    if rt.providerRegistry.providers.hasKey(provider):
      for model in rt.providerRegistry.providers[provider].models:
        if model.id == id:
          rt.currentModel = model
          break
  if not keepThinking:
    rt.thinkingLevel = savedThinking.get(rt.thinkingLevel)
  rt.thinkingLevel = clampThinkingLevel(rt.currentModel, rt.thinkingLevel)

proc switchSession*(rt: AgentRuntime, session: SessionManager) =
  if rt.session != session:
    if not rt.subagentManager.isNil:
      rt.subagentManager.close()
      rt.subagentManager = nil
    rt.session.close()
    rt.session = session
  rt.restoreSessionState()

proc newAgentRuntime*(
  cfg: ConfigBundle,
  providerRegistry: ProviderRegistry,
  toolRegistry: ToolRegistry,
  mcpManager: McpManager,
  skills: seq[Skill],
  security: SecurityPolicy,
  session: SessionManager,
  initialModel: ModelConfig,
  thinkingLevel: ThinkingLevel,
  cliApiKey = "",
  cliAppendPrompts: seq[string] = @[],
  askQuestion: AskQuestionCallback = nil,
  promptTemplates: seq[PromptTemplate] = @[],
  keepModel = false,
  keepThinking = false,
  maxTurnsPerRun: Positive = MaxAgentTurnsPerRun
): AgentRuntime =
  ## Wire together all subsystems into a ready-to-run AgentRuntime.
  result = AgentRuntime(
    cfg: cfg,
    providerRegistry: providerRegistry,
    toolRegistry: toolRegistry,
    mcpManager: mcpManager,
    skills: skills,
    promptTemplates: promptTemplates,
    security: security,
    session: session,
    sessionsRoot: resolveSessionsRoot(cfg),
    currentModel: initialModel,
    thinkingLevel: thinkingLevel,
    cliApiKey: cliApiKey,
    cliAppendPrompts: cliAppendPrompts,
    askQuestion: askQuestion,
    maxTurnsPerRun: maxTurnsPerRun,
    steeringQueue: @[],
    followUpQueue: @[],
    lastAssistantText: "",
    lastDiff: ""
  )
  let discoveredProfiles = discoverSubagentProfiles(cfg.agentDir, cfg.cwd, cfg.projectTrusted)
  result.subagentProfiles = discoveredProfiles.profiles
  result.subagentProfileDiagnostics = discoveredProfiles.diagnostics
  result.maxAgentDepth = SubagentMaxDepth
  result.restoreSessionState(keepModel, keepThinking)

proc switchModel*(rt: AgentRuntime, newModel: ModelConfig) =
  ## Switch active model and record ModelChangeEntry in session history.
  rt.currentModel = newModel
  rt.session.appendModelChange(newModel.provider, newModel.id)

proc switchThinkingLevel*(rt: AgentRuntime, level: ThinkingLevel) =
  ## Switch thinking level and record ThinkingLevelChangeEntry in session history.
  rt.thinkingLevel = level
  rt.session.appendThinkingChange(level)

proc emitQueueUpdate*(rt: AgentRuntime, onEvent: AgentEventCallback) =
  if not onEvent.isNil:
    var ev = AgentEvent(kind: aekQueueUpdate)
    for prompt in rt.steeringQueue: ev.queuedSteering.add(prompt.text)
    for prompt in rt.followUpQueue: ev.queuedFollowUps.add(prompt.text)
    onEvent(ev)

proc appendObservedMessage(rt: AgentRuntime, msg: AgentMessage, onEvent: AgentEventCallback): string =
  result = rt.session.appendMessage(msg)
  if not onEvent.isNil:
    onEvent(AgentEvent(kind: aekMessage, observedMessage: msg, observedEntryId: result))

proc appendQueuedPrompts(rt: AgentRuntime, queue: var seq[QueuedPrompt], mode: QueueMode,
                         onEvent: AgentEventCallback): bool =
  if queue.len == 0:
    return false
  let count = if mode == qmAll: queue.len else: 1
  for i in 0 ..< count:
    let prompt = queue[i]
    discard rt.appendObservedMessage(rt.buildUserPromptMessage(prompt.text, extraImages = prompt.images), onEvent)
  if mode == qmAll:
    queue.setLen(0)
  else:
    queue.delete(0)
  rt.emitQueueUpdate(onEvent)
  true

proc prepareSubagent(rt: AgentRuntime, profile: AgentProfile,
                     contextMode: SubagentContext,
                     outputSchema: JsonNode): SubagentRequest =
  result.cwd = rt.cfg.cwd
  var model = rt.currentModel
  if profile.model.strip().len > 0:
    try:
      model = rt.providerRegistry.resolveModel(rt.cfg, profile.model, "", rt.cliApiKey)[0]
    except CatchableError as e:
      result.access.error = "Unknown model " & profile.model & ": " & e.msg
      return
  result.model = model
  result.access = rt.providerRegistry.prepareProviderAccess(rt.cfg, model, rt.cliApiKey)
  result.model.headers.clear()
  result.model.samplingParams = newJObject()
  let sampling = model.samplingParams
  if not sampling.isNil and sampling.kind == JObject:
    for key in ["temperature", "top_p", "top_k", "seed", "frequency_penalty", "presence_penalty"]:
      if sampling.hasKey(key): result.model.samplingParams[key] = sampling[key]
  let modelLimit = result.model.maxTokens
  result.model.maxTokens = if modelLimit > 0: min(modelLimit, SubagentMaxOutputTokens) else: SubagentMaxOutputTokens
  result.thinking = if profile.thinking.isSome: profile.thinking.get else: rt.thinkingLevel
  result.agentDir = rt.cfg.agentDir
  result.security = effectiveSecurityMode(profile, rt.security.mode)
  result.readOnly = effectiveReadOnly(profile, rt.security.mode)
  result.network = profile.network
  result.sandboxMode = rt.security.sandboxMode
  result.tools = effectiveTools(profile, rt.toolRegistry.activeNames)
  result.maxTurns = effectiveMaxTurns(profile, rt.maxTurnsPerRun)
  result.timeoutSeconds = SubagentRunSeconds
  result.sessionsRoot = if rt.session.persist: rt.sessionsRoot else: ""
  result.parentSessionPath = rt.session.filePath
  result.depth = rt.agentDepth + 1
  result.maxDepth = if rt.maxAgentDepth > 0: rt.maxAgentDepth else: SubagentMaxDepth
  result.allowSpawn = profile.spawn and result.depth < result.maxDepth
  if result.allowSpawn:
    result.profiles = rt.subagentProfiles
  result.profile = profile.name
  result.profileBody = profile.body
  result.outputSchema = if outputSchema.isNil: newJNull() else: outputSchema
  result.contextMode = $contextMode
  result.contextMessages = newJNull()
  result.compaction = rt.cfg.settings.compaction
  result.loopDetection = rt.cfg.settings.loopDetection
  result.emptyReply = rt.cfg.settings.emptyReply
  result.proxy = rt.cfg.settings.httpProxy
  result.httpTimeoutMs = rt.cfg.settings.httpIdleTimeoutMs
  result.retry = rt.cfg.settings.retry
  if contextMode == scFork:
    var arr = newJArray()
    for msg in rt.session.buildActiveContext().messages:
      arr.add(msg.toJson())
    let encoded = encodeJsonUtf8(arr)
    if encoded.len > SubagentMaxContextBytes:
      result.contextError = "Forked context exceeds " & $SubagentMaxContextBytes & " bytes."
    else:
      result.contextMessages = arr

proc runPrompt*(
  rt: AgentRuntime,
  rawPrompt: string,
  explicitFiles: openArray[string] = [],
  onEvent: AgentEventCallback = nil,
  abort: AbortFlag = nil,
  extraImages: openArray[ContentBlock] = [],
  literalPrompt = false
): AgentMessage =
  ## Submit a user prompt and run the agent tool-calling loop to completion.
  let turnAbort = if abort.isNil: newAbortFlag() else: abort
  let previousIdle = turnAbort.onIdle
  let idle = if previousIdle.isNil: rt.providerRegistry.onIdleTick else: previousIdle
  var pool: SubagentManager = nil
  if rt.subagentsEnabled:
    if rt.subagentManager.isNil:
      rt.subagentManager = newSubagentManager(rt.cfg.cwd, rt.cfg.agentDir, rt.session.id)
    pool = rt.subagentManager
    pool.beginRun()
  if pool.isNil:
    turnAbort.onIdle = idle
  else:
    turnAbort.onIdle = proc() =
      if not idle.isNil: idle()
      pool.poll()
  defer: turnAbort.onIdle = previousIdle
  if not pool.isNil:
    for report in pool.takeReports():
      var text = "[subagent report: " & report.profile & " (" & report.id & ")]\n" & report.text
      if report.text.len == 0 and report.structured != nil and report.structured.kind != JNull:
        text.add($report.structured)
      if report.error.len > 0 and report.text.len == 0:
        text.add(report.error)
      discard rt.appendObservedMessage(newUserMessage(text), onEvent)
      rt.session.totalUsage.inputTokens += report.usage.inputTokens
      rt.session.totalUsage.outputTokens += report.usage.outputTokens
      rt.session.totalUsage.cacheReadTokens += report.usage.cacheReadTokens
      rt.session.totalUsage.cacheWriteTokens += report.usage.cacheWriteTokens
      rt.session.totalUsage.totalTokens += report.usage.totalTokens
      rt.session.totalUsage.costTotal += report.usage.costTotal
      if not onEvent.isNil:
        onEvent(AgentEvent(kind: aekNotice,
          text: "Subagent " & report.id & " (" & report.profile & ") finished."))
  let firstNewEntry = rt.session.entries.len
  if not onEvent.isNil:
    onEvent(AgentEvent(kind: aekRunStart))
  let promptIdentity = rt.promptIdentityHash()
  let previousIdentity = rt.session.readPromptIdentity()
  if previousIdentity.len > 0 and rt.session.entries.len > 0 and
      previousIdentity != promptIdentity and not onEvent.isNil:
    onEvent(AgentEvent(kind: aekNotice,
      text: "Prompt cache prefix changed (system prompt, tools, or skills); the provider may miss its cache."))
  discard rt.session.writePromptIdentity(promptIdentity)
  let userMsg = if literalPrompt: newUserMessage(rawPrompt)
    else: rt.buildUserPromptMessage(rawPrompt, explicitFiles, extraImages)
  discard rt.appendObservedMessage(userMsg, onEvent)
  let snapshotStore = openFileSnapshotStore(rt.session)

  var turns = 0
  var emptyReplyRetries = 0
  var lastAssistant = AgentMessage(role: mrAssistant, timestampMs: nowUnixMs(), stopReason: srStop)
  let loopGuard = newLoopGuard(LoopGuardConfig(
    enabled: rt.cfg.settings.loopDetection.enabled,
    warnAfter: rt.cfg.settings.loopDetection.warnAfter,
    abortAfter: rt.cfg.settings.loopDetection.abortAfter))

  while true:
    if turnAbort.aborted:
      lastAssistant.stopReason = srAborted
      break
    if turns >= rt.maxTurnsPerRun:
      lastAssistant.stopReason = srTurnLimit
      break

    inc turns
    discard rt.compactSession(force = false, onEvent = onEvent, abort = turnAbort)

    let sysPrompt = rt.runtimeSystemPrompt()
    let toolSchemas = rt.toolRegistry.declaredToolSchemas()

    if turnAbort.aborted:
      lastAssistant.stopReason = srAborted
      break

    var assistantMsg: AgentMessage
    for attempt in 0..1:
      let (historyMsgs, _, _) = rt.session.buildActiveContext()
      if not onEvent.isNil:
        onEvent(AgentEvent(kind: aekTurnStart, turnIndex: turns, modelId: rt.currentModel.id))
      assistantMsg = rt.providerRegistry.streamCompletion(
        cfg = rt.cfg, model = rt.currentModel, systemPrompt = sysPrompt, messages = historyMsgs,
        tools = toolSchemas, thinkingLevel = rt.thinkingLevel, cliApiKey = rt.cliApiKey,
        onEvent = proc(sev: StreamEvent) =
          if not onEvent.isNil:
            onEvent(AgentEvent(kind: aekStream, streamEvent: sev)),
        abort = turnAbort)
      if attempt == 0 and not turnAbort.aborted and contextOverflow(assistantMsg) and
          rt.compactSession(onEvent = onEvent, abort = turnAbort, overflow = true).isSome:
        if not onEvent.isNil:
          onEvent(AgentEvent(kind: aekAssistantEnd, assistantMessage: assistantMsg))
        continue
      break

    if turnAbort.aborted:
      assistantMsg.stopReason = srAborted
    if assistantMsg.stopReason in {srLength, srError, srAborted}:
      var complete: seq[ContentBlock]
      for blockItem in assistantMsg.assistantBlocks:
        if blockItem.kind != ckToolCall: complete.add(blockItem)
      assistantMsg.assistantBlocks = complete

    lastAssistant = assistantMsg
    let txt = collectText(assistantMsg.assistantBlocks)
    if txt.strip().len > 0:
      rt.lastAssistantText = txt

    # Persist assistant turn unless completely empty error
    let assistantEntryId = if assistantMsg.assistantBlocks.len > 0 or assistantMsg.stopReason == srError:
        rt.session.appendMessage(assistantMsg)
      else: ""

    if not onEvent.isNil:
      onEvent(AgentEvent(kind: aekAssistantEnd, assistantMessage: assistantMsg, assistantEntryId: assistantEntryId))

    let hasVisibleText = txt.strip().len > 0
    let hasToolCalls = collectToolCalls(assistantMsg.assistantBlocks).len > 0
    if hasVisibleText or hasToolCalls:
      emptyReplyRetries = 0
    if assistantMsg.stopReason == srStop and not hasVisibleText and not hasToolCalls and
        not turnAbort.aborted and rt.cfg.settings.emptyReply.enabled and
        emptyReplyRetries < rt.cfg.settings.emptyReply.maxRetries and
        rt.steeringQueue.len == 0 and rt.followUpQueue.len == 0:
      inc emptyReplyRetries
      if not onEvent.isNil:
        onEvent(AgentEvent(kind: aekNotice,
          text: "Model returned an empty reply; asking it to continue (" &
            $emptyReplyRetries & "/" & $rt.cfg.settings.emptyReply.maxRetries & ")."))
      discard rt.appendObservedMessage(newUserMessage(EmptyReplyNudge), onEvent)
      continue
    if assistantMsg.stopReason == srStop and not hasVisibleText and not hasToolCalls and
        emptyReplyRetries > 0 and not turnAbort.aborted and not onEvent.isNil:
      onEvent(AgentEvent(kind: aekNotice, text: "Model returned an empty reply again; stopping this run."))

    if assistantMsg.stopReason in {srError, srAborted, srLength}:
      if not onEvent.isNil:
        onEvent(AgentEvent(kind: aekTurnEnd, assistantMessage: assistantMsg))
      break

    let toolCalls = collectToolCalls(assistantMsg.assistantBlocks)
    if toolCalls.len == 0:
      if not onEvent.isNil:
        onEvent(AgentEvent(kind: aekTurnEnd, assistantMessage: assistantMsg))
      if turnAbort.aborted:
        lastAssistant.stopReason = srAborted
        break
      if rt.steeringQueue.len == 0 and rt.followUpQueue.len == 0:
        break
      if turns < rt.maxTurnsPerRun:
        let appended = rt.appendQueuedPrompts(rt.steeringQueue, rt.steeringMode, onEvent) or
          rt.appendQueuedPrompts(rt.followUpQueue, rt.followUpMode, onEvent)
        if appended:
          loopGuard.reset()
          emptyReplyRetries = 0
      continue

    let toolCtx = ToolContext(
      cwd: rt.cfg.cwd,
      settings: rt.cfg.settings,
      security: rt.security,
      askQuestion: rt.askQuestion,
      abort: turnAbort,
      sessionId: rt.session.id,
      modelId: rt.currentModel.provider & "/" & rt.currentModel.id
    )
    if not pool.isNil:
      toolCtx.subagentTool = proc(name: string, args: JsonNode): ToolOutput =
        if name == "spawn_agent":
          let profileName = args{"agent"}.getStr("general").strip()
          let profileOpt = findProfile(rt.subagentProfiles, profileName)
          if profileOpt.isNone:
            return subagentToolError("Unknown agent profile: " & profileName)
          let profile = profileOpt.get
          let contextParsed = parseContextMode(args{"context"}.getStr(""))
          let contextMode = if contextParsed.isSome: contextParsed.get else: profile.context
          let isolationParsed = parseIsolation(args{"isolation"}.getStr(""))
          let isolation = if isolationParsed.isSome: isolationParsed.get else: profile.isolation
          var schemaOpt = profile.outputSchema
          let inputSchema = args{"output_schema"}
          if not inputSchema.isNil and inputSchema.kind == JObject:
            schemaOpt = some(inputSchema)
          let schemaNode = if schemaOpt.isSome: schemaOpt.get else: newJNull()
          pool.spawn(profile,
            task = args{"task"}.getStr().strip(),
            description = args{"description"}.getStr(""),
            background = args{"background"}.getBool(profile.background),
            contextMode = contextMode,
            isolation = isolation,
            outputSchema = schemaNode,
            prepare = proc(p: AgentProfile): SubagentRequest =
              rt.prepareSubagent(p, contextMode, schemaNode))
        else:
          pool.manage(name, args, turnAbort)

    var loopAborted = false
    var loopAbortReason = ""

    var toolResults: seq[AgentMessage]
    for toolIndex, tc in toolCalls.pairs:
      if turnAbort.aborted:
        let abortedOut = ToolOutput(content: @[textBlock("Tool execution cancelled by user")], isError: true)
        let toolMessage = newToolResultMessage(tc.id, tc.name, abortedOut)
        toolResults.add(toolMessage)
        discard rt.appendObservedMessage(toolMessage, onEvent)
        continue

      if not onEvent.isNil:
        onEvent(AgentEvent(kind: aekToolStart, toolCallId: tc.id, toolName: tc.name, toolArgs: tc.arguments))
        let id = tc.id
        let name = tc.name
        let args = tc.arguments
        var partial = ""
        toolCtx.onOutput = proc(delta: string) =
          if partial.len < DefaultMaxBytes:
            partial.add(delta[0 ..< utf8BoundaryBefore(delta, min(delta.len, DefaultMaxBytes - partial.len))])
            onEvent(AgentEvent(kind: aekToolUpdate, updateToolCallId: id, updateToolName: name,
              updateToolArgs: args, partialOutput: partial))

      let toolStarted = getMonoTime()
      var outp = rt.toolRegistry.invokeTool(tc.name, tc.arguments, toolCtx)
      let observation = loopGuard.observe(tc.name, tc.arguments, outp)
      if observation.verdict in {lvWarn, lvAbort}:
        let notice = loopNoticeText(tc.name, observation.repeats, observation.verdict == lvAbort)
        outp.content.add(textBlock("[harness note] " & notice))
        if not onEvent.isNil:
          onEvent(AgentEvent(kind: aekNotice, text: notice))
        if observation.verdict == lvAbort:
          loopAborted = true
          loopAbortReason = notice
      if outp.diff.len > 0:
        rt.lastDiff = outp.diff

      if not onEvent.isNil:
        onEvent(AgentEvent(kind: aekToolEnd, endToolCallId: tc.id, endToolName: tc.name, toolOutput: outp,
          toolDurationMs: (getMonoTime() - toolStarted).inMilliseconds))

      var prepared: PreparedChanges = nil
      if snapshotStore.isSome and rt.session.persist and outp.mutations.len > 0:
        try:
          prepared = snapshotStore.get.prepare(tc.id, tc.name, rt.session.cwd, rt.security, outp.mutations)
        except CatchableError as e:
          snapshotStore.get.diagnostics.add("Snapshot capture failed: " & e.msg)

      let toolMessage = newToolResultMessage(tc.id, tc.name, outp)
      toolResults.add(toolMessage)
      let toolEntryId = rt.appendObservedMessage(toolMessage, onEvent)
      if prepared != nil:
        snapshotStore.get.commit(toolEntryId, prepared)

      if loopAborted:
        for skippedIndex in toolIndex + 1 ..< toolCalls.len:
          let skipped = toolCalls[skippedIndex]
          let skippedOut = ToolOutput(
            content: @[textBlock("Skipped: the run was stopped after a repeated identical tool call.")],
            isError: true)
          let skippedMessage = newToolResultMessage(skipped.id, skipped.name, skippedOut)
          toolResults.add(skippedMessage)
          discard rt.appendObservedMessage(skippedMessage, onEvent)
        break

    if not onEvent.isNil:
      onEvent(AgentEvent(kind: aekTurnEnd, assistantMessage: assistantMsg, turnToolResults: toolResults))
    if loopAborted:
      lastAssistant.stopReason = srError
      lastAssistant.errorMessage = loopAbortReason
      break
    if not turnAbort.aborted and turns < rt.maxTurnsPerRun:
      if rt.appendQueuedPrompts(rt.steeringQueue, rt.steeringMode, onEvent):
        loopGuard.reset()
        emptyReplyRetries = 0

  if turnAbort.aborted:
    lastAssistant.stopReason = srAborted
  if not pool.isNil:
    pool.endRun(keepForeground = lastAssistant.stopReason notin {srAborted, srError})
  if not onEvent.isNil:
    var messages: seq[AgentMessage]
    for i in firstNewEntry ..< rt.session.entries.len:
      let entry = rt.session.entries[i]
      if entry.kind == sekMessage: messages.add(entry.message)
    onEvent(AgentEvent(kind: aekRunEnd, finalMessage: lastAssistant, totalTurns: turns, runMessages: messages))
  lastAssistant
