# Secret detection and redaction shared by tool output, checkpoints, hooks, and taint.

import std/[json, strutils]

type
  SecretPattern = object
    prefix: string
    minSuffix: int
    kind: string

const SecretPatterns = [
  SecretPattern(prefix: "sk-ant-", minSuffix: 12, kind: "anthropic-key"),
  SecretPattern(prefix: "sk-proj-", minSuffix: 12, kind: "openai-key"),
  SecretPattern(prefix: "sk_live_", minSuffix: 12, kind: "stripe-key"),
  SecretPattern(prefix: "sk-", minSuffix: 16, kind: "api-key"),
  SecretPattern(prefix: "github_pat_", minSuffix: 20, kind: "github-token"),
  SecretPattern(prefix: "ghp_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "gho_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "ghs_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "ghu_", minSuffix: 12, kind: "github-token"),
  SecretPattern(prefix: "glpat-", minSuffix: 12, kind: "gitlab-token"),
  SecretPattern(prefix: "xoxb-", minSuffix: 10, kind: "slack-token"),
  SecretPattern(prefix: "xoxp-", minSuffix: 10, kind: "slack-token"),
  SecretPattern(prefix: "AKIA", minSuffix: 16, kind: "aws-access-key"),
  SecretPattern(prefix: "AIza", minSuffix: 30, kind: "google-api-key")
]

proc isTokenChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', '+', '/', '='}

proc startsWithAt(text, prefix: string, index: int): bool =
  if index < 0 or index + prefix.len > text.len:
    return false
  for i in 0 ..< prefix.len:
    if text[index + i] != prefix[i]:
      return false
  true

proc redactPrivateKeyBlock(text: string, start: int): tuple[stop: int, found: bool] =
  ## Return the first byte after a PEM private-key block, or the end of text.
  var lineEnd = start
  while lineEnd < text.len and text[lineEnd] != '\n':
    inc lineEnd
  let firstLine = text[start ..< lineEnd]
  if firstLine.find("PRIVATE KEY-----") < 0:
    return (start, false)
  let endMarker = "-----END "
  var search = lineEnd
  while search < text.len:
    let endAt = text.find(endMarker, search)
    if endAt < 0:
      return (text.len, true)
    let after = text.find("-----", endAt + endMarker.len)
    if after >= 0 and text[endAt ..< after + 5].find("PRIVATE KEY-----") >= 0:
      var stop = after + 5
      if stop < text.len and text[stop] == '\r': inc stop
      if stop < text.len and text[stop] == '\n': inc stop
      return (stop, true)
    search = endAt + endMarker.len
  (text.len, true)

proc redactSecrets*(text: string): tuple[text: string, changed: bool] =
  ## Replace complete known secret tokens. The surrounding text is preserved.
  if text.len == 0:
    return ("", false)
  var output = newStringOfCap(text.len)
  var i = 0
  var changed = false
  while i < text.len:
    if startsWithAt(text, "-----BEGIN ", i):
      let keyBlock = redactPrivateKeyBlock(text, i)
      if keyBlock.found:
        output.add("[REDACTED:private-key]")
        i = keyBlock.stop
        changed = true
        continue
    var matched = false
    for pattern in SecretPatterns:
      if not startsWithAt(text, pattern.prefix, i):
        continue
      var stop = i + pattern.prefix.len
      while stop < text.len and isTokenChar(text[stop]):
        inc stop
      if stop - i >= pattern.prefix.len + pattern.minSuffix:
        output.add("[REDACTED:" & pattern.kind & "]")
        i = stop
        changed = true
        matched = true
        break
    if matched:
      continue
    if startsWithAt(text, "Bearer ", i) or startsWithAt(text, "bearer ", i):
      var stop = i + 7
      while stop < text.len and isTokenChar(text[stop]):
        inc stop
      if stop - (i + 7) >= 8:
        output.add(text[i ..< i + 7] & "[REDACTED:bearer-token]")
        i = stop
        changed = true
        continue
    output.add(text[i])
    inc i
  (output, changed)

proc containsKnownSecret*(text: string): bool =
  redactSecrets(text).changed

proc redactJsonStrings*(node: JsonNode): JsonNode =
  ## Redact string values recursively; useful for structured sub-agent reports.
  if node.isNil:
    return node
  case node.kind
  of JString:
    result = %redactSecrets(node.getStr()).text
  of JArray:
    result = newJArray()
    for item in node.items:
      result.add(redactJsonStrings(item))
  of JObject:
    result = newJObject()
    for key, value in node.pairs:
      result[key] = redactJsonStrings(value)
  else:
    result = node
