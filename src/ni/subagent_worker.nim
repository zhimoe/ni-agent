# Private child entry point. One request per process and no project startup hooks.

import std/[json, jsonutils, monotimes, options, os, strutils, times]
when defined(windows):
  import std/winlean
else:
  import std/posix
import ./[agent, config, provider, sandbox, session, subagents, subagent_profiles,
          tools, trust, types, utf8, jsonschema]

proc watchParent() {.thread.} =
  # Read the pipe directly. A blocking stdio read can hold its stream lock
  # while the worker's main thread is flushing streams during process exit.
  var byte: char
  when defined(windows):
    let input = getStdHandle(STD_INPUT_HANDLE)
    var count: int32
    while readFile(input, addr byte, 1, addr count, nil) != 0 and count > 0: discard
    discard terminateProcess(getCurrentProcess(), 130)
  else:
    while true:
      let count = posix.read(STDIN_FILENO, addr byte, 1)
      if count <= 0 and (count == 0 or osLastError() != OSErrorCode(EINTR)): break
    exitnow(130)

proc sendFrame(frame: JsonNode) =
  stdout.writeLine(encodeJsonUtf8(frame))
  stdout.flushFile()

proc clip(text: string): string =
  if text.len <= SubagentMaxResultBytes: return text
  text[0 ..< utf8BoundaryBefore(text, SubagentMaxResultBytes)] & "\n[Subagent output truncated]"

proc resultFrame(request: SubagentRequest, stopReason, output, error, schemaError: string,
                 structured: JsonNode, turns: int, usage: Usage,
                 sessionId, sessionPath: string): JsonNode =
  %*{
    "type": "result",
    "protocol": SubagentProtocol,
    "profile": request.profile,
    "turns": turns,
    "usage": toJson(usage),
    "stopReason": stopReason,
    "output": output,
    "error": error,
    "schemaError": schemaError,
    "structured": structured,
    "sessionId": sessionId,
    "sessionPath": sessionPath
  }

proc runSubagentWorker*(): int =
  var line: string
  if not stdin.readLine(line): return 1
  let request = jsonTo(parseJson(line), SubagentRequest)
  if request.task.len == 0 or request.task.len > SubagentMaxTaskBytes or request.agentDir.len == 0:
    return 1
  var parentWatcher: Thread[void]
  createThread(parentWatcher, watchParent)

  let cwd = getCurrentDir()
  let policy = newSecurityPolicy(cwd, request.agentDir, request.security)
  policy.workspaceReadsOnly = request.readOnly
  var sandboxMode = request.sandboxMode
  if not request.network and sandboxMode == sandboxOff:
    sandboxMode = if request.readOnly: sandboxReadOnly else: sandboxWorkspaceWrite
  if request.readOnly and sandboxMode == sandboxOff and
      ("bash" in request.tools or "powershell" in request.tools):
    sandboxMode = sandboxReadOnly
  var sandboxError = ""
  if sandboxMode != sandboxOff:
    try:
      policy.configureSandbox(sandboxMode)
    except CatchableError as e:
      sandboxError = e.msg
  defer: policy.closeSandbox()

  var systemPrompt = "You are a sub-agent. Complete the assigned task within the current workspace. " &
    "Return a concise report with file references and anything you could not verify."
  if request.readOnly:
    systemPrompt.add(" You are read-only: do not modify files or run commands that write.")
  if request.profileBody.len > 0:
    systemPrompt.add("\n\n" & request.profileBody)

  let settings = NiSettings(
    httpProxy: request.proxy,
    httpIdleTimeoutMs: request.httpTimeoutMs,
    retry: request.retry,
    compaction: request.compaction,
    loopDetection: request.loopDetection,
    emptyReply: request.emptyReply,
    securityMode: request.security
  )
  let cfg = ConfigBundle(cwd: cwd, agentDir: request.agentDir, settings: settings,
    customSystemPrompt: systemPrompt)
  let registry = newProviderRegistry(cfg)
  registry.resolvedAccess = some(request.access)

  var sm: SessionManager
  if request.sessionsRoot.len > 0:
    sm = newSessionManager(cwd, request.sessionsRoot, persist = true,
      parentSessionPath = request.parentSessionPath)
  else:
    sm = newSessionManager(cwd, "", persist = false)
  defer: sm.close()

  sendFrame(%*{
    "type": "ready",
    "protocol": SubagentProtocol,
    "profile": request.profile,
    "sessionId": sm.id,
    "sessionPath": sm.filePath
  })

  if sandboxError.len > 0:
    sendFrame(resultFrame(request, "error", "", clip(sandboxError), "",
      newJNull(), 0, sm.totalUsage, sm.id, sm.filePath))
    return 1

  if request.contextMessages != nil and request.contextMessages.kind == JArray:
    for item in request.contextMessages.items:
      let parsed = parseAgentMessage(item)
      if parsed.isSome:
        discard sm.appendMessage(parsed.get)

  let enabled = request.tools
  var model = request.model
  model.maxTokens = clamp(model.maxTokens, 1, SubagentMaxOutputTokens)
  let rt = newAgentRuntime(cfg, registry, newToolRegistry(enabled), nil, @[], policy, sm,
    model, request.thinking,
    maxTurnsPerRun = clamp(request.maxTurns, 1, SubagentHardMaxTurns))
  let abort = newAbortFlag()
  let started = getMonoTime()
  let timeoutSeconds = if request.timeoutSeconds > 0: request.timeoutSeconds else: SubagentRunSeconds
  var timedOut = false
  abort.onIdle = proc() =
    if (getMonoTime() - started).inSeconds >= timeoutSeconds:
      timedOut = true
      abort.aborted = true
  var turns = 0
  let reply = rt.runPrompt(request.task, abort = abort, literalPrompt = true,
    onEvent = proc(ev: AgentEvent) =
      case ev.kind
      of aekTurnStart:
        turns = max(turns, ev.turnIndex)
      of aekAssistantEnd:
        sendFrame(%*{"type": "usage", "turns": turns, "usage": toJson(sm.totalUsage)})
      else: discard)

  var outputText = clip(collectText(reply.assistantBlocks))
  var structured: JsonNode = newJNull()
  var schemaError = ""
  let schema = request.outputSchema
  if schema != nil and schema.kind == JObject:
    let extracted = extractJson(outputText)
    if extracted.value.isNone:
      schemaError = extracted.error
    else:
      let errors = validate(schema, extracted.value.get)
      if errors.len == 0:
        structured = extracted.value.get
      else:
        schemaError = errors.join("; ")
    if schemaError.len > 0 and not timedOut and reply.stopReason == srStop:
      let nudge = "Your previous report did not match the requested JSON schema: " & schemaError &
        "\nReturn only a JSON value that matches the schema."
      let oldTurns = rt.maxTurnsPerRun
      rt.maxTurnsPerRun = 2
      let retry = rt.runPrompt(nudge, abort = abort, literalPrompt = true)
      rt.maxTurnsPerRun = oldTurns
      let retryText = clip(collectText(retry.assistantBlocks))
      if retryText.len > 0:
        outputText = retryText
      let retryExtracted = extractJson(outputText)
      if retryExtracted.value.isSome:
        let errors = validate(schema, retryExtracted.value.get)
        if errors.len == 0:
          structured = retryExtracted.value.get
          schemaError = ""
        else:
          schemaError = errors.join("; ")
      else:
        schemaError = retryExtracted.error

  let detail =
    if timedOut: "Subagent exceeded its runtime limit"
    elif schemaError.len > 0: schemaError
    elif reply.errorMessage.len > 0: clip(reply.errorMessage)
    elif reply.stopReason == srTurnLimit: "Subagent reached its turn limit"
    else: ""
  sendFrame(resultFrame(request,
    stopReason = (if timedOut: "timeout" else: $reply.stopReason),
    output = outputText,
    error = detail,
    schemaError = schemaError,
    structured = structured,
    turns = turns,
    usage = sm.totalUsage,
    sessionId = sm.id,
    sessionPath = sm.filePath))
  0
