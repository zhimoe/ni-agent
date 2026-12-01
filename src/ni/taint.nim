# Untrusted-data framing for model context. Session storage stays unframed.

import std/[strutils]
import ./[types, config, redaction]

const UntrustedOpen = "<untrusted-data source=\""
const UntrustedClose = "</untrusted-data>"

proc escapeAttribute(text: string): string =
  result = text.replace("&", "&amp;").replace("\"", "&quot;")
    .replace("<", "&lt;").replace(">", "&gt;")

proc escapeContent(text: string): string =
  # The model must not be able to close the frame from inside tool output.
  text.replace(UntrustedClose, "&lt;/untrusted-data&gt;")

proc taintUntrusted*(source, text: string): string =
  if text.len == 0:
    return UntrustedOpen & escapeAttribute(source) & "\">\n" & UntrustedClose
  UntrustedOpen & escapeAttribute(source) & "\">\n" & escapeContent(text) & "\n" & UntrustedClose

proc taintEnabled*(safety: SafetySettings): bool =
  safety.taintData

proc sourceForTool*(toolName: string): string =
  ## Harness control results are trusted JSON; everything else is external data.
  case toolName
  of "ask_question", "tool_search", "spawn_agent", "send_agent", "list_agents",
     "wait_agent", "cancel_agent":
    ""
  else:
    if toolName.len == 0: "tool" else: "tool:" & toolName

proc redactToolText*(text: string, safety: SafetySettings): string =
  if safety.redactSecrets:
    redactSecrets(text).text
  else:
    text

proc redactBlocks*(blocks: seq[ContentBlock], safety: SafetySettings): seq[ContentBlock] =
  result = @[]
  for blockItem in blocks:
    var copy = blockItem
    if copy.kind == ckText and safety.redactSecrets:
      copy.text = redactSecrets(copy.text).text
    result.add(copy)

proc redactToolOutput*(output: ToolOutput, safety: SafetySettings): ToolOutput =
  result = output
  if not safety.redactSecrets:
    return
  result.content = redactBlocks(output.content, safety)
  if output.diff.len > 0:
    result.diff = redactSecrets(output.diff).text

proc taintToolResult*(msg: AgentMessage, safety: SafetySettings): AgentMessage =
  result = msg
  if not safety.taintData:
    return
  let source = sourceForTool(msg.toolName)
  if source.len == 0:
    return
  var blocks: seq[ContentBlock] = @[]
  for blockItem in msg.resultBlocks:
    var copy = blockItem
    if copy.kind == ckText:
      if copy.text.startsWith(UntrustedOpen):
        blocks.add(copy)
        continue
      copy.text = taintUntrusted(source, copy.text)
    blocks.add(copy)
  result.resultBlocks = blocks

proc taintMessages*(messages: seq[AgentMessage], safety: SafetySettings): seq[AgentMessage] =
  ## Redact and frame external tool output for one provider request.
  for message in messages:
    var copy = message
    if message.role == mrToolResult:
      if safety.redactSecrets:
        copy.resultBlocks = redactBlocks(copy.resultBlocks, safety)
      copy = taintToolResult(copy, safety)
    result.add(copy)
