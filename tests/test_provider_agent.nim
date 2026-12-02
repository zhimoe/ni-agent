# Unit and integration tests for LLM providers (SSE streaming, DeepSeek reasoning_content, OpenAI Responses), sessions, and Agent loop.

import std/[json, options, os, strutils, tables, unittest]
import ../src/ni/[types, config, trust, provider, tools, mcp, session, agent, loopguard, file_snapshots, rewind, sha256,
                 storage_paths]

suite "Provider SSE Streaming, Session Tree, and Multi-turn Agent Loop":
  test "OpenAI Completions SSE streaming with DeepSeek reasoning_content & multi-chunk tool_calls":
    let tmp = getTempDir() / ("ni_prov_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(storagePath(tmp))

    var capturedBodies: seq[JsonNode] = @[]
    var callNum = 0

    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc callNum
      capturedBodies.add(parseJson(body))
      if callNum == 1:
        # Simulate HTTP 429 on attempt 1 to verify automatic transient retry!
        return HttpStreamResponse(statusCode: 429, errorBody: """{"error":{"message":"Rate limit"}}""")
      elif callNum == 2:
        onLine("""data: {"choices":[{"delta":{"reasoning_content":"Let's ask "}}]}""")
        onLine("""data: {"choices":[{"delta":{"reasoning_content":"the user first."}}]}""")
        onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_q1","type":"function","function":{"name":"ask_question","arguments":"{\"questions\":[{\"question\":\"Pick"}}]}}]}""")
        onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":" target\",\"options\":[{\"label\":\"hello.txt\"}]}]}"}}]},"finish_reason":"tool_calls"}]}""")
        onLine("""data: {"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":40,"total_tokens":160}}""")
        onLine("data: [DONE]")
        return HttpStreamResponse(statusCode: 200)
      elif callNum == 3:
        onLine("""data: {"choices":[{"delta":{"reasoning_content":"Writing file now."}}]}""")
        onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_w1","type":"function","function":{"name":"write","arguments":"{\"path\":\"hello.txt\",\"content\":\"Hello from ni!\\n\"}"}}]},"finish_reason":"tool_calls"}]}""")
        onLine("data: [DONE]")
        return HttpStreamResponse(statusCode: 200)
      else:
        onLine("""data: {"choices":[{"delta":{"content":"Created hello.txt successfully."},"finish_reason":"stop"}],"usage":{"prompt_tokens":200,"completion_tokens":12,"total_tokens":212}}""")
        onLine("data: [DONE]")
        return HttpStreamResponse(statusCode: 200)

    let agentDir = tmp / "agent"
    let ws = tmp / "ws"
    createDir(agentDir)
    createDir(ws)
    saveApiKeyCredential(agentDir, "deepseek", "sk-mock-deepseek")

    let cfg = loadConfigBundle(ws, agentDir)
    cfg.settings.retry.baseDelayMs = 100
    let provReg = newProviderRegistry(cfg, mockTransport)
    let toolReg = newToolRegistry(cfg.settings.defaultTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = true, sessionName = "Test Run")
    let sec = newSecurityPolicy(ws, agentDir, smBalanced)
    let (dsReasoner, _) = provReg.resolveModel(cfg, "deepseek/deepseek-reasoner")

    var askInvoked = false
    let mockAsk: AskQuestionCallback = proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
      askInvoked = true
      check questions.len == 1
      check questions[0].question == "Pick target"
      @[AskQuestionAnswer(id: questions[0].id, question: questions[0].question, selected: @["hello.txt"])]

    let rt = newAgentRuntime(
      cfg = cfg,
      providerRegistry = provReg,
      toolRegistry = toolReg,
      mcpManager = mcpMgr,
      skills = @[],
      security = sec,
      session = sess,
      initialModel = dsReasoner,
      thinkingLevel = tlHigh,
      askQuestion = mockAsk
    )

    let finalMsg = rt.runPrompt("Create the chosen file")
    check askInvoked == true
    check finalMsg.stopReason == srStop
    check collectText(finalMsg.assistantBlocks) == "Created hello.txt successfully."
    check readFile(ws / "hello.txt") == "Hello from ni!\n"

    # Verify DeepSeek multi-turn tool call payload replayed reasoning_content on prior assistant turn!
    check capturedBodies.len == 4
    let thirdPayloadMsgs = capturedBodies[2]["messages"]
    var sawReplayedReasoning = false
    for m in thirdPayloadMsgs.items:
      if m{"role"}.getStr("") == "assistant" and m.hasKey("reasoning_content"):
        if m["reasoning_content"].getStr() == "Let's ask the user first.":
          sawReplayedReasoning = true
    check sawReplayedReasoning == true

    # Verify Pi v3 JSONL session reload, fork, and compaction
    check fileExists(sess.filePath)
    let reloaded = loadSessionFile(sess.filePath, persist = false)
    let (reloadedMsgs, _, _) = reloaded.buildActiveContext()
    check reloadedMsgs.len == 6 # user -> assistant(ask) -> toolResult -> assistant(write) -> toolResult -> assistant(done)

    let forked = forkSession(sess.filePath, ws, tmp / "sessions")
    let (forkMsgs, _, _) = forked.buildActiveContext()
    check forkMsgs.len == 6

    # The agent loop recorded the write's before/after snapshots.
    let snapStore = openFileSnapshotStore(reloaded).get()
    let snapIndex = snapStore.loadIndex()
    require snapIndex.len == 1
    check snapIndex[0].tool == "write"
    check snapIndex[0].rel == "hello.txt"
    check snapIndex[0].existedBefore == false
    check snapIndex[0].afterHash == sha256Hex("Hello from ni!\n")

    # Rewinding to before the write deletes the created file.
    let firstId = reloaded.entries[1].id # first message after session_info
    let plan = planRewind(reloaded, snapStore, firstId)
    check plan.actions.len == 1
    let rw = applyRewind(reloaded, snapStore, plan)
    check rw.branchMoved
    check not fileExists(ws / "hello.txt")

    # Test branching back to first entry
    check reloaded.branchTo(firstId) == true
    let (branchedMsgs, _, _) = reloaded.buildActiveContext()
    check branchedMsgs.len == 1

  test "DeepSeek replays tool output containing malformed UTF-8 from a saved session":
    let tmp = getTempDir() / ("ni_utf8_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)

    let sess = newSessionManager(tmp, tmp / "sessions", persist = true)
    discard sess.appendMessage(newUserMessage("检查输出 😀"))
    discard sess.appendMessage(AgentMessage(role: mrAssistant, assistantBlocks: @[
      toolCallBlock("call_utf8", "bash", %*{"command": "echo test"})
    ]))
    # A clipped CJK character and byte sequences encoding invalid Unicode scalar values.
    let legacyOutput = "中文\xE4\xB8\n\xED\xA0\x80|\xF4\x90\x80\x80|\xE0\x80\x80 😀"
    let validOutput = "中文�\n���|����|��� 😀"
    discard sess.appendMessage(AgentMessage(role: mrToolResult, toolCallId: "call_utf8",
      toolName: "bash", resultBlocks: @[textBlock(legacyOutput)]))
    let repairedJsonLine = readFile(sess.filePath).strip().splitLines()[^1]
    check parseJson(repairedJsonLine)["message"]["content"][0]["text"].getStr() == validOutput

    # Simulate a session written by an older version that emitted the raw bytes.
    let saved = readFile(sess.filePath)
    let legacyJsonl = saved.replace(escapeJson(validOutput), escapeJson(legacyOutput))
    require legacyJsonl != saved
    writeFile(sess.filePath, legacyJsonl)
    let (messages, _, _) = loadSessionFile(sess.filePath, persist = false).buildActiveContext()
    require messages.len == 3
    check collectText(messages[^1].resultBlocks) == validOutput
    check readFile(sess.filePath) == legacyJsonl

    let transport: HttpStreamTransport = proc(
      url, httpMethod: string, headers: Table[string, string], body, proxyUrl: string,
      timeoutMs: int, abort: AbortFlag, onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      let payload = parseJson(body)["messages"]
      check payload[0]["content"].getStr() == "检查输出 😀"
      check payload[2]["tool_call_id"].getStr() == "call_utf8"
      check payload[2]["content"].getStr() == validOutput
      onLine("""data: {"choices":[{"delta":{"content":"OK"},"finish_reason":"stop"}]}""")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, tmp / "agent")
    let registry = newProviderRegistry(cfg, transport)
    let (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-chat", cliApiKey = "test-key")
    let reply = registry.streamCompletion(cfg = cfg, model = model, systemPrompt = "",
      messages = messages, tools = @[], thinkingLevel = tlOff, cliApiKey = "test-key")
    check reply.stopReason == srStop
    check collectText(reply.assistantBlocks) == "OK"

    let (liveMessages, _, _) = sess.buildActiveContext()
    check collectText(liveMessages[^1].resultBlocks) == legacyOutput
    let liveReply = registry.streamCompletion(cfg = cfg, model = model, systemPrompt = "",
      messages = liveMessages, tools = @[], thinkingLevel = tlOff, cliApiKey = "test-key")
    check liveReply.stopReason == srStop
    let exported = sess.exportSessionToFile(tmp / "export.jsonl")
    let (exportedMessages, _, _) = loadSessionFile(exported, persist = false).buildActiveContext()
    require exportedMessages.len == 3
    check escapeJson(validOutput) in readFile(exported)

  test "Context overflow compacts once and preserves all results for the retained tool call":
    let tmp = getTempDir() / ("ni_overflow_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let sess = newSessionManager(tmp, tmp / "sessions", persist = false)
    discard sess.appendMessage(newUserMessage(repeat("old context ", 120)))
    discard sess.appendMessage(AgentMessage(role: mrAssistant, assistantBlocks: @[textBlock("Earlier reply")]))
    discard sess.appendMessage(AgentMessage(role: mrAssistant, assistantBlocks: @[
      toolCallBlock("first_call", "read", %*{"path": "first"}),
      toolCallBlock("second_call", "read", %*{"path": "second"})]))
    for id in ["first_call", "second_call"]:
      discard sess.appendMessage(newToolResultMessage(id, "read", ToolOutput(content: @[textBlock(id)])))
    var requests: seq[JsonNode]
    let transport: HttpStreamTransport = proc(url, httpMethod: string, headers: Table[string, string],
        body, proxyUrl: string, timeoutMs: int, abort: AbortFlag,
        onLine: HttpLineChunkCallback): HttpStreamResponse =
      requests.add(parseJson(body)["messages"])
      if requests.len == 1:
        return HttpStreamResponse(statusCode: 400, errorBody: """{"error":{"message":"context_length_exceeded"}}""")
      let text = if requests.len == 2: "Earlier work summarized" else: "Recovered"
      onLine("data: " & $(%*{"choices": [{"delta": {"content": text}, "finish_reason": "stop"}]}))
      HttpStreamResponse(statusCode: 200)
    let cfg = loadConfigBundle(tmp, tmp / "agent")
    cfg.settings.compaction.keepRecentTokens = 250
    let registry = newProviderRegistry(cfg, transport)
    let (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-flash", cliApiKey = "test-key")
    let runtime = newAgentRuntime(cfg, registry, newToolRegistry(@[]),
      McpManager(servers: initOrderedTable[string, McpServerSession]()), @[], newSecurityPolicy(tmp, cfg.agentDir),
      sess, model, tlOff, cliApiKey = "test-key")
    let reply = runtime.runPrompt("Continue")
    check collectText(reply.assistantBlocks) == "Recovered"
    require requests.len == 3
    check "Earlier work summarized" in requests[^1][1]["content"].getStr()
    check "old context" notin $requests[^1]
    var resultIds: seq[string]
    for index, message in requests[^1].elems:
      if message{"role"}.getStr() == "tool":
        if resultIds.len == 0:
          check requests[^1][index - 1]["tool_calls"].len == 2
        resultIds.add(message["tool_call_id"].getStr())
    check resultIds == @["first_call", "second_call"]

  test "A selected session branch persists until another entry is appended":
    let tmp = getTempDir() / ("ni_leaf_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let session = newSessionManager(tmp, tmp / "sessions")
    let first = session.appendMessage(newUserMessage("First"))
    let second = session.appendMessage(newUserMessage("Second"))
    check session.branchTo(first)
    let reopened = loadSessionFile(session.filePath, persist = false)
    check reopened.leafId == first
    require reopened.activeBranchEntries().len == 1
    let external = session.filePath
    let last = session.appendMessage(newUserMessage("Another branch"))
    check loadSessionFile(external, persist = false).leafId == last
    check session.branchTo(second)
    check loadSessionFile(external, persist = false).leafId == second
    check session.branchTo("")
    check loadSessionFile(external, persist = false).activeBranchEntries().len == 0

  test "Resume and fork keep Pi extension entries and their parent links":
    let tmp = getTempDir() / ("ni_extensions_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let sourcePath = tmp / "pi.jsonl"
    writeFile(sourcePath, """
{"type":"session","version":3,"id":"extended"}
{"type":"message","id":"before","parentId":null,"message":{"role":"user","content":"Before","timestamp":0}}
{"type":"branch_summary","id":"other","parentId":"before","fromId":"old","summary":"Prior branch"}
{"type":"message","id":"after","parentId":"other","message":{"role":"user","content":"After","timestamp":0}}
""")
    let resumed = loadSessionFile(sourcePath, persist = false)
    let branched = forkSession(sourcePath, tmp, tmp / "sessions")
    defer: branched.close()
    let forked = loadSessionFile(branched.filePath, persist = false)
    for sm in [resumed, forked]:
      let history = sm.buildActiveContext().messages
      require history.len == 2
      check collectText(history[0].userBlocks) == "Before"
      check collectText(history[1].userBlocks) == "After"
      let entries = sm.activeBranchEntries()
      require entries.len == 3
      let opaque = entries[1].entryToJson()
      check opaque["type"].getStr() == "branch_summary"
      check opaque["fromId"].getStr() == "old"
      check opaque["summary"].getStr() == "Prior branch"
      check opaque["parentId"].getStr() == "before"
      check entries[2].parentId == "other"

  test "Steering batches attachments and file references before one-at-a-time follow-ups":
    let tmp = getTempDir() / ("ni_queue_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    writeFile(tmp / "notes.txt", "queue context")

    var requests: seq[JsonNode]
    let transport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      requests.add(parseJson(body)["messages"])
      onLine("""data: {"choices":[{"delta":{"content":"Received"},"finish_reason":"stop"}]}""")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, tmp / "agent")
    let registry = newProviderRegistry(cfg, transport)
    let (model, _) = registry.resolveModel(cfg, "deepseek/deepseek-chat", cliApiKey = "test-key")
    let rt = newAgentRuntime(
      cfg, registry, newToolRegistry(@[]),
      McpManager(servers: initOrderedTable[string, McpServerSession]()), @[],
      newSecurityPolicy(tmp, cfg.agentDir), newSessionManager(tmp, tmp / "sessions", persist = false),
      model, tlOff, cliApiKey = "test-key"
    )
    rt.steeringMode = qmAll
    rt.steeringQueue = @[
      QueuedPrompt(text: "steer with image", images: @[imageBlock("AQID", "image/png")]),
      QueuedPrompt(text: "check @notes.txt")
    ]
    rt.followUpQueue = @[QueuedPrompt(text: "first follow-up"), QueuedPrompt(text: "second follow-up")]

    discard rt.runPrompt("Start")
    require requests.len == 4
    let steerMessages = requests[1]
    check steerMessages[steerMessages.len - 2]["content"][1]["image_url"]["url"].getStr() == "data:image/png;base64,AQID"
    check "queue context" in steerMessages[steerMessages.len - 1]["content"].getStr()
    check requests[2][requests[2].len - 1]["content"].getStr() == "first follow-up"
    check requests[3][requests[3].len - 1]["content"].getStr() == "second follow-up"

  test "OpenAI Responses (/v1/responses) SSE streaming adapter":
    let tmp = getTempDir() / ("ni_resp_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)

    var truncated = false
    let mockResponsesTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      check url.endsWith("/responses")
      onLine("""data: {"type":"response.reasoning_summary_text.delta","delta":"Checking..."}""")
      onLine("""data: {"type":"response.output_text.delta","delta":"Responses API "}""")
      onLine("""data: {"type":"response.output_text.delta","delta":"works!"}""")
      if truncated:
        onLine("""data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":50,"output_tokens":10,"total_tokens":60}}}""")
      else:
        onLine("""data: {"type":"response.completed","response":{"usage":{"input_tokens":50,"output_tokens":10,"total_tokens":60}}}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(tmp, tmp / "agent")
    let provReg = newProviderRegistry(cfg, mockResponsesTransport)
    let (gpt5, _) = provReg.resolveModel(cfg, "openai/gpt-5", cliApiKey = "sk-test-oai")
    check gpt5.api == "openai-responses"

    let reply = provReg.streamCompletion(
      cfg = cfg,
      model = gpt5,
      systemPrompt = "Be concise.",
      messages = @[newUserMessage("Ping")],
      tools = @[],
      thinkingLevel = tlMedium,
      cliApiKey = "sk-test-oai"
    )
    check reply.stopReason == srStop
    check collectThinking(reply.assistantBlocks) == "Checking..."
    check collectText(reply.assistantBlocks) == "Responses API works!"
    check reply.usage.totalTokens == 60

    truncated = true
    let partialReply = provReg.streamCompletion(cfg = cfg, model = gpt5, systemPrompt = "",
      messages = @[newUserMessage("Ping")], tools = @[], thinkingLevel = tlMedium,
      cliApiKey = "sk-test-oai")
    check partialReply.stopReason == srLength
    check collectText(partialReply.assistantBlocks) == "Responses API works!"
    check partialReply.usage.totalTokens == 60

  test "Provider errors classify into retryable categories and honor Retry-After":
    proc failure(status: int; text: string; retryAfterMs = 0): AgentMessage =
      AgentMessage(role: mrAssistant, stopReason: srError, errorMessage: text,
        errorStatus: status, retryAfterMs: retryAfterMs)

    check classifyProviderError(failure(429, "rate limit exceeded")) == pekRateLimit
    check retryableError(pekRateLimit, patient = false)
    check classifyProviderError(failure(529, "server overloaded")) == pekOverloaded
    check retryableError(pekOverloaded, patient = false)
    check classifyProviderError(failure(500, "internal server error")) == pekServer
    check classifyProviderError(failure(0, "connection reset by peer")) == pekNetwork
    check classifyProviderError(failure(0, "Provider 'x' HTTP 503: unavailable")) == pekServer
    check classifyProviderError(failure(401, "invalid api key")) == pekAuth
    check not retryableError(pekAuth, patient = true)
    check classifyProviderError(failure(400, "maximum context length exceeded")) == pekContext
    check not retryableError(pekContext, patient = true)
    check classifyProviderError(failure(400, "bad request")) == pekRequest
    check classifyProviderError(failure(402, "insufficient quota")) == pekQuota
    check not retryableError(pekQuota, patient = false)
    check retryableError(pekQuota, patient = true)

    check parseRetryAfterMs({"retry-after": "2"}.toTable) == 2000
    check parseRetryAfterMs({"retry-after": "0.25"}.toTable) == 250
    check parseRetryAfterMs({"retry-after-ms": "25"}.toTable) == 25
    check parseRetryAfterMs({"x-ratelimit-reset-requests": "6m0s"}.toTable) == 360_000
    check parseRetryAfterMs({"x-ratelimit-reset-after": "1.5s"}.toTable) == 1500
    check parseRetryAfterMs(initTable[string, string]()) == 0

  test "Loop guard warns once then aborts on identical repeated tool results":
    let guard = newLoopGuard(LoopGuardConfig(enabled: true, warnAfter: 3, abortAfter: 6))
    let args = %*{"path": "same.txt"}
    let output = ToolOutput(content: @[textBlock("unchanged")])

    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvWarn
    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvContinue
    check guard.observe("read", args, output).verdict == lvAbort

    # A different result is progress and resets the strike count.
    let changed = ToolOutput(content: @[textBlock("changed")])
    check guard.observe("read", args, changed).verdict == lvContinue
    check guard.observe("read", args, changed).verdict == lvContinue
    check guard.observe("read", args, changed).verdict == lvWarn

    # Different arguments are a different call even with the same result.
    let otherArgs = %*{"path": "other.txt"}
    check guard.observe("read", otherArgs, changed).verdict == lvContinue

  test "Agent run stops after the loop guard's abort threshold":
    let tmp = getTempDir() / ("ni_loop_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let agentDir = tmp / "agent"
    let ws = tmp / "ws"
    createDir(agentDir)
    createDir(ws)
    writeFile(ws / "note.txt", "same result\n")
    saveApiKeyCredential(agentDir, "deepseek", "sk-mock-deepseek")

    var calls = 0
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc calls
      onLine("""data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_r","type":"function","function":{"name":"read","arguments":"{\"path\":\"note.txt\"}"}}]},"finish_reason":"tool_calls"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir)
    let provReg = newProviderRegistry(cfg, mockTransport)
    let toolReg = newToolRegistry(cfg.settings.defaultTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = true)
    defer: sess.close()
    let sec = newSecurityPolicy(ws, agentDir, smBalanced)
    let (model, _) = provReg.resolveModel(cfg, "deepseek/deepseek-reasoner")
    let rt = newAgentRuntime(cfg = cfg, providerRegistry = provReg, toolRegistry = toolReg,
      mcpManager = mcpMgr, skills = @[], security = sec, session = sess,
      initialModel = model, thinkingLevel = tlOff)

    var notices: seq[string]
    let finalMsg = rt.runPrompt("Read forever", onEvent = proc(ev: AgentEvent) =
      if ev.kind == aekNotice: notices.add(ev.text))
    check finalMsg.stopReason == srError
    check "Loop detected" in finalMsg.errorMessage
    check calls == cfg.settings.loopDetection.abortAfter
    check notices.len == 2  # one warning, one abort
    check "try a different approach" in notices[0]
    check "stopping this run" in notices[1]

  test "Empty replies auto-continue once before ending the run":
    let tmp = getTempDir() / ("ni_empty_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)
    let agentDir = tmp / "agent"
    let ws = tmp / "ws"
    createDir(agentDir)
    createDir(ws)
    saveApiKeyCredential(agentDir, "deepseek", "sk-mock-deepseek")

    var calls = 0
    let mockTransport: HttpStreamTransport = proc(
      url, httpMethod: string,
      headers: Table[string, string],
      body, proxyUrl: string,
      timeoutMs: int,
      abort: AbortFlag,
      onLine: HttpLineChunkCallback
    ): HttpStreamResponse =
      inc calls
      if calls == 1:
        onLine("""data: {"choices":[{"delta":{},"finish_reason":"stop"}]}""")
      else:
        onLine("""data: {"choices":[{"delta":{"content":"Recovered after empty reply"},"finish_reason":"stop"}]}""")
      onLine("data: [DONE]")
      HttpStreamResponse(statusCode: 200)

    let cfg = loadConfigBundle(ws, agentDir)
    check cfg.settings.emptyReply.enabled
    check cfg.settings.emptyReply.maxRetries == 2
    let provReg = newProviderRegistry(cfg, mockTransport)
    let toolReg = newToolRegistry(cfg.settings.defaultTools)
    let mcpMgr = McpManager(servers: initOrderedTable[string, McpServerSession](), diagnostics: @[], workspaceRoot: ws)
    let sess = newSessionManager(ws, tmp / "sessions", persist = false)
    let sec = newSecurityPolicy(ws, agentDir, smBalanced)
    let (model, _) = provReg.resolveModel(cfg, "deepseek/deepseek-reasoner")
    let rt = newAgentRuntime(cfg = cfg, providerRegistry = provReg, toolRegistry = toolReg,
      mcpManager = mcpMgr, skills = @[], security = sec, session = sess,
      initialModel = model, thinkingLevel = tlOff)

    var notices: seq[string]
    let finalMsg = rt.runPrompt("Do the task", onEvent = proc(ev: AgentEvent) =
      if ev.kind == aekNotice: notices.add(ev.text))
    check finalMsg.stopReason == srStop
    check collectText(finalMsg.assistantBlocks) == "Recovered after empty reply"
    check calls == 2
    check notices.len == 1
    check "empty reply" in notices[0]
    # The nudge is part of the persisted conversation the next request sees.
    let (history, _, _) = sess.buildActiveContext()
    var sawNudge = false
    for message in history:
      if message.role == mrUser and collectText(message.userBlocks) == EmptyReplyNudge:
        sawNudge = true
    check sawNudge

  test "Prompt identity sidecar survives a session reload":
    let tmp = getTempDir() / ("ni_identity_" & $nowUnixMs())
    createDir(tmp)
    defer: removeDir(tmp)

    let sess = newSessionManager(tmp, tmp / "sessions", persist = true)
    defer: sess.close()
    discard sess.appendMessage(newUserMessage("hello"))
    check sess.promptIdentityPath().len > 0
    check sess.writePromptIdentity("hash-123")
    check sess.readPromptIdentity() == "hash-123"

    let reloaded = loadSessionFile(sess.filePath, persist = false)
    check reloaded.readPromptIdentity() == "hash-123"
    check not reloaded.writePromptIdentity("hash-456")
    check reloaded.readPromptIdentity() == "hash-123"
