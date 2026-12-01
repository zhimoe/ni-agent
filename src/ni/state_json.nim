# Transport-neutral state, model, context-usage, and prompt JSON builders.

import std/json
import ./[types, config, session, agent]

proc modelToRpcJson*(m: ModelConfig): JsonNode =
  %*{
    "id": m.id,
    "name": m.name,
    "provider": m.provider,
    "api": m.api,
    "baseUrl": m.baseUrl,
    "reasoning": m.reasoning,
    "input": m.inputs,
    "contextWindow": m.contextWindow,
    "maxTokens": m.maxTokens,
    "cost": {
      "input": m.cost.input,
      "output": m.cost.output,
      "cacheRead": m.cost.cacheRead,
      "cacheWrite": m.cost.cacheWrite
    }
  }

proc buildRpcStateJson*(rt: AgentRuntime, isStreaming = false, isCompacting = false): JsonNode =
  let (msgs, _, _) = rt.session.buildActiveContext()
  result = %*{
    "model": modelToRpcJson(rt.currentModel),
    "thinkingLevel": $rt.thinkingLevel,
    "isStreaming": isStreaming,
    "isCompacting": isCompacting,
    "steeringMode": $rt.steeringMode,
    "followUpMode": $rt.followUpMode,
    "sessionId": rt.session.id,
    "autoCompactionEnabled": rt.cfg.settings.compaction.enabled,
    "messageCount": msgs.len,
    "pendingMessageCount": rt.steeringQueue.len + rt.followUpQueue.len
  }
  if rt.session.filePath.len > 0:
    result["sessionFile"] = %rt.session.filePath
  if rt.session.displayName.len > 0:
    result["sessionName"] = %rt.session.displayName

proc buildContextUsageJson*(rt: AgentRuntime, messages: openArray[AgentMessage]): JsonNode =
  let window = rt.currentModel.contextWindow
  if window <= 0:
    return nil

  let branch = rt.session.activeBranchEntries()
  for i in countdown(branch.high, 0):
    let entry = branch[i]
    if entry.kind == sekCompaction:
      return %*{"tokens": newJNull(), "contextWindow": window, "percent": newJNull()}
    if entry.kind == sekMessage and entry.message.role == mrAssistant and
        entry.message.stopReason notin {srError, srAborted}:
      let usage = entry.message.usage
      if max(usage.totalTokens, usage.inputTokens + usage.outputTokens +
          usage.cacheReadTokens + usage.cacheWriteTokens) > 0:
        break

  let tokens = if messages.len == 0: 0 else: estimateContextTokens(rt.runtimeSystemPrompt(), messages)
  %*{"tokens": tokens, "contextWindow": window, "percent": tokens.float * 100 / window.float}

proc readPrompt*(payload: JsonNode): QueuedPrompt =
  result.text = payload{"message"}.getStr("")
  let images = payload{"images"}
  if not images.isNil and images.kind == JArray:
    for img in images:
      let data = img{"data"}.getStr("")
      if data.len > 0:
        result.images.add(imageBlock(data, img{"mimeType"}.getStr("image/png")))
