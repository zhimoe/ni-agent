# Secret detection and redaction shared by tool output, checkpoints, hooks, and taint.

import std/[base64, json, strutils]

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

proc startsWithAt(text, prefix: string, index: int): bool =
  if index < 0 or index + prefix.len > text.len:
    return false
  for i in 0 ..< prefix.len:
    if text[index + i] != prefix[i]:
      return false
  true

proc isTokenChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', '+', '/', '='}

proc isBase64UrlChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-'}

proc isBase64Char(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '+', '/', '=', '-', '_'}

proc isAwsSecretChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '/', '+', '='}

proc isBoundaryBefore(text: string, idx: int): bool =
  idx == 0 or text[idx - 1] notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc matchJwtAt(text: string, start: int): int =
  ## Return end index of a 3-part JWT (eyJ<hdr>.<payload>.<sig>) at start, or -1.
  if not isBoundaryBefore(text, start) or not startsWithAt(text, "eyJ", start):
    return -1
  var stop = start
  while stop < text.len and (isBase64UrlChar(text[stop]) or text[stop] == '.'):
    inc stop
  let candidate = text[start ..< stop]
  let parts = candidate.split('.')
  if parts.len != 3:
    return -1
  if parts[0].len < 10 or parts[1].len < 10 or parts[2].len < 10:
    return -1
  stop

proc looksLikeBasicCredential(text: string, prefixStart: int, token: string): bool =
  if token.len < 8:
    return false
  let lookbackStart = max(0, prefixStart - 24)
  let before = text[lookbackStart ..< prefixStart].toLowerAscii()
  if "authorization:" in before or "authorization=" in before or "proxy-authorization:" in before:
    return true
  if token.endsWith("="):
    return true
  try:
    let decoded = base64.decode(token)
    if ':' notin decoded or decoded.len < 3:
      return false
    for ch in decoded:
      if ord(ch) < 32 or ord(ch) == 127:
        return false
    true
  except CatchableError:
    false

proc matchAwsSecretAssignment(text: string, start: int): tuple[valStart, valEnd: int, found: bool] =
  ## Match aws_secret_access_key / AWS_SECRET_ACCESS_KEY / awsSecretAccessKey = <40-char secret>.
  if not isBoundaryBefore(text, start):
    return (0, 0, false)
  const keys = [
    "aws_secret_access_key",
    "aws-secret-access-key",
    "awssecretaccesskey"
  ]
  var keyEnd = -1
  for k in keys:
    if start + k.len <= text.len and text[start ..< start + k.len].toLowerAscii() == k:
      keyEnd = start + k.len
      break
  if keyEnd < 0:
    return (0, 0, false)
  var p = keyEnd
  while p < text.len and text[p] in {' ', '\t', '"', '\''}:
    inc p
  if p >= text.len or text[p] notin {'=', ':'}:
    return (0, 0, false)
  inc p
  while p < text.len and text[p] in {' ', '\t', '"', '\''}:
    inc p
  let valStart = p
  while p < text.len and isAwsSecretChar(text[p]):
    inc p
  if p - valStart >= 32:
    return (valStart, p, true)
  (0, 0, false)

proc redactPrivateKeyBlock(text: string, start: int): tuple[stop: int, found: bool] =
  ## Return the first byte after a PEM private-key block, or the end of text.
  ## Works on both multiline PEM and single-line JSON-escaped PEM strings.
  let headerMarker = "PRIVATE KEY-----"
  let limit = min(text.len, start + 96)
  let headerPos = text[start ..< limit].find(headerMarker)
  if headerPos < 0:
    return (start, false)
  let endMarker = "-----END "
  var search = start + headerPos + headerMarker.len
  while search < text.len:
    let endAt = text.find(endMarker, search)
    if endAt < 0:
      return (text.len, true)
    let after = text.find("-----", endAt + endMarker.len)
    if after >= 0 and text[endAt ..< after + 5].find(headerMarker) >= 0:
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
    if i + 7 <= text.len and text[i ..< i + 7].toLowerAscii() == "bearer ":
      var stop = i + 7
      while stop < text.len and isTokenChar(text[stop]):
        inc stop
      if stop - (i + 7) >= 8:
        output.add(text[i ..< i + 7] & "[REDACTED:bearer-token]")
        i = stop
        changed = true
        continue
    if i + 6 <= text.len and isBoundaryBefore(text, i) and text[i ..< i + 6].toLowerAscii() == "basic ":
      var stop = i + 6
      while stop < text.len and isBase64Char(text[stop]):
        inc stop
      if looksLikeBasicCredential(text, i, text[i + 6 ..< stop]):
        output.add(text[i ..< i + 6] & "[REDACTED:basic-auth]")
        i = stop
        changed = true
        continue
    let jwtEnd = matchJwtAt(text, i)
    if jwtEnd > i:
      output.add("[REDACTED:jwt]")
      i = jwtEnd
      changed = true
      continue
    let awsMatch = matchAwsSecretAssignment(text, i)
    if awsMatch.found:
      output.add(text[i ..< awsMatch.valStart] & "[REDACTED:aws-secret-key]")
      i = awsMatch.valEnd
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
