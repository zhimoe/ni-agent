# Portable session + file-snapshot checkpoints (directory bundles).

import std/[json, options, os, sets, strutils, tempfiles, times]
import ./[types, config, session, file_snapshots, sha256, release_info, utf8]

const
  CheckpointFormat* = "ni-checkpoint"
  CheckpointVersion* = 1

type
  CheckpointError* = object of CatchableError

  CheckpointExport* = object
    path*: string
    sessionId*: string
    sessionBytes*: int
    blobs*: int
    skippedSecrets*: seq[string]
    redactedSession*: bool

  CheckpointImport* = object
    sessionPath*: string
    sessionId*: string
    originalSessionId*: string
    renamed*: bool

const SecretPatterns = [
  "sk-ant-", "sk-proj-", "sk_live_", "ghp_", "gho_", "ghs_", "ghu_",
  "github_pat_", "glpat-", "xoxb-", "xoxp-", "AKIA", "AIza", "-----BEGIN "
]

proc looksLikeSecret*(text: string): bool =
  for pattern in SecretPatterns:
    if pattern in text:
      return true

proc redactKnownSecrets*(text: string): tuple[text: string, changed: bool] =
  var redacted = text
  for pattern in SecretPatterns:
    if pattern in redacted:
      redacted = redacted.replace(pattern, "[REDACTED:" & pattern.strip(chars = {'-', ' ', '_'}) & "]")
  (redacted, redacted != text)

proc writeJsonAtomic(path: string, node: JsonNode) =
  let dir = parentDir(path)
  if dir.len > 0:
    createDir(dir)
  let (f, temporary) = createTempFile(".ni-checkpoint-", "", (if dir.len > 0: dir else: getCurrentDir()))
  try:
    try:
      f.write(encodeJsonUtf8(node))
      f.flushFile()
    finally:
      f.close()
    moveFile(temporary, path)
  finally:
    if fileExists(temporary):
      removeFile(temporary)

proc readSessionHeader(path: string): JsonNode =
  let raw = stripUtf8Bom(readFile(path))
  let firstLine = raw.split('\n')[0].strip()
  if firstLine.len == 0:
    raise newException(CheckpointError, "Session file is empty: " & path)
  let node = try: parseJson(firstLine)
    except CatchableError:
      raise newException(CheckpointError, "Session file has no valid header: " & path)
  if node.kind != JObject or node{"type"}.getStr("") != "session":
    raise newException(CheckpointError, "Session file does not start with a session header: " & path)
  node

proc lastEntryId(raw: string): string =
  var lines = raw.split('\n')
  for i in countdown(lines.high, 0):
    let t = lines[i].strip()
    if t.len == 0:
      continue
    try:
      let node = parseJson(t)
      let id = node{"id"}.getStr("")
      if id.len > 0:
        return id
    except CatchableError:
      discard
  ""

proc exportCheckpoint*(sm: SessionManager, store: Option[FileSnapshotStore], outDir: string): CheckpointExport =
  ## Export the raw session tree, its leaf cursor, and all referenced snapshots.
  if sm.isNil or sm.filePath.len == 0 or not fileExists(sm.filePath):
    raise newException(CheckpointError, "Only a session with an on-disk JSONL can be exported.")
  result.sessionId = sm.id
  result.path = outDir
  createDir(outDir)

  let rawSession = readFile(sm.filePath)
  let rawOut = redactKnownSecrets(rawSession)
  writeFile(outDir / "session.jsonl", rawOut.text)
  result.sessionBytes = rawOut.text.len
  result.redactedSession = rawOut.changed

  var hasLeaf = false
  var leafNode: JsonNode = nil
  let leafPath = sm.filePath & ".leaf"
  if fileExists(leafPath):
    try:
      leafNode = parseFile(leafPath)
      hasLeaf = true
    except CatchableError:
      hasLeaf = false
  if hasLeaf:
    # The JSONL may have been redacted; refresh the size so the cursor stays valid.
    leafNode["size"] = %rawOut.text.len
    writeJsonAtomic(outDir / "session.jsonl.leaf", leafNode)

  var blobs = newJArray()
  var skipped = newJArray()
  if store.isSome:
    let filesDir = outDir / "files"
    createDir(filesDir / "blobs")
    if fileExists(store.get.indexFile):
      copyFile(store.get.indexFile, filesDir / "index.jsonl")
    var seen = initHashSet[string]()
    for record in store.get.loadIndex():
      for hash in [record.beforeHash, record.afterHash]:
        if hash.len == 0 or hash in seen:
          continue
        seen.incl(hash)
        if hash.len != 64:
          skipped.add(%hash)
          continue
        let data = store.get.loadBlob(hash)
        if data.isNone:
          skipped.add(%hash)
          continue
        if sha256Hex(data.get) != hash:
          skipped.add(%hash)
          continue
        if looksLikeSecret(data.get):
          skipped.add(%hash)
          result.skippedSecrets.add(hash)
          continue
        writeFile(filesDir / "blobs" / hash, data.get)
        blobs.add(%*{"hash": hash, "size": data.get.len})
        inc result.blobs

  let manifest = %*{
    "format": CheckpointFormat,
    "version": CheckpointVersion,
    "niVersion": NiVersion,
    "createdAt": nowIsoUtc(),
    "sessionId": sm.id,
    "cwd": sm.cwd,
    "head": sm.leafId,
    "entries": sm.entries.len,
    "sessionBytes": result.sessionBytes,
    "redactedSession": result.redactedSession,
    "hasLeaf": hasLeaf,
    "blobs": blobs,
    "skippedBlobs": skipped
  }
  writeJsonAtomic(outDir / "manifest.json", manifest)

proc readManifest(dir: string): JsonNode =
  let path = dir / "manifest.json"
  if not fileExists(path):
    raise newException(CheckpointError, "Missing manifest.json in " & dir)
  let node = try: parseFile(path)
    except CatchableError:
      raise newException(CheckpointError, "Invalid manifest.json in " & dir)
  if node.kind != JObject or node{"format"}.getStr("") != CheckpointFormat:
    raise newException(CheckpointError, "Not a Ni checkpoint: " & dir)
  let version = node{"version"}.getInt(0)
  if version < 1 or version > CheckpointVersion:
    raise newException(CheckpointError, "Unsupported checkpoint version: " & $version)
  node

proc sessionIdsIn(path: string): HashSet[string] =
  result = initHashSet[string]()
  for line in lines(path):
    let t = line.strip()
    if t.len == 0:
      continue
    try:
      let node = parseJson(t)
      let id = node{"id"}.getStr("")
      if id.len > 0:
        result.incl(id)
    except CatchableError:
      discard

proc uniqueSessionPath(sessionsRoot, cwd, id: string): string =
  let bucket = sessionsRoot / sanitizeCwdBucket(cwd)
  createDir(bucket)
  let stamp = now().utc.format("yyyyMMdd'T'HHmmss")
  var path = bucket / (stamp & "_" & id & ".jsonl")
  var suffix = 1
  while fileExists(path) or fileExists(path & ".lock"):
    path = bucket / (stamp & "_" & id & "_" & $suffix & ".jsonl")
    inc suffix
  path

proc importCheckpoint*(dir, sessionsRoot, targetCwd: string, force = false): CheckpointImport =
  ## Import a checkpoint bundle into the sessions root for `targetCwd`.
  discard readManifest(dir)
  let sourceSession = dir / "session.jsonl"
  if not fileExists(sourceSession):
    raise newException(CheckpointError, "Missing session.jsonl in " & dir)
  let header = readSessionHeader(sourceSession)
  result.originalSessionId = header{"id"}.getStr("")
  if result.originalSessionId.len == 0:
    raise newException(CheckpointError, "Checkpoint session header has no id.")
  result.sessionId = result.originalSessionId
  let existing = findSessionByExactId(sessionsRoot, targetCwd, result.sessionId)
  if existing.isSome:
    if not force:
      raise newException(CheckpointError,
        "A session with id " & result.sessionId & " already exists; use --force to import a renamed copy.")
    result.sessionId = genSessionUuid()
    result.renamed = true

  let raw = stripUtf8Bom(readFile(sourceSession))
  let firstNewline = raw.find('\n')
  let headerLine = if firstNewline >= 0: raw[0 ..< firstNewline] else: raw
  let rest = if firstNewline >= 0: raw[firstNewline + 1 .. ^1] else: ""
  var newHeader = try: parseJson(headerLine)
    except CatchableError:
      raise newException(CheckpointError, "Invalid session header.")
  newHeader["id"] = %result.sessionId
  newHeader["cwd"] = %targetCwd
  let newRaw = encodeJsonUtf8(newHeader) & "\n" & rest
  let dest = uniqueSessionPath(sessionsRoot, targetCwd, result.sessionId)
  writeFile(dest, newRaw)
  result.sessionPath = dest

  let filesDir = dir / "files"
  if dirExists(filesDir):
    let destFiles = dest & ".files"
    createDir(destFiles / "blobs")
    if fileExists(filesDir / "index.jsonl"):
      copyFile(filesDir / "index.jsonl", destFiles / "index.jsonl")
    let blobsDir = filesDir / "blobs"
    if dirExists(blobsDir):
      for kind, path in walkDir(blobsDir):
        if kind != pcFile:
          continue
        let name = extractFilename(path)
        let data = readFile(path)
        if name.len != 64 or sha256Hex(data) != name:
          raise newException(CheckpointError, "Corrupt checkpoint blob: " & name)
        writeFile(destFiles / "blobs" / name, data)

  let leafPath = dir / "session.jsonl.leaf"
  if fileExists(leafPath):
    try:
      var leaf = parseFile(leafPath)
      let leafId = leaf{"leafId"}.getStr("")
      let ids = sessionIdsIn(dest)
      if leafId.len == 0 or leafId in ids:
        leaf["lastEntryId"] = %lastEntryId(newRaw)
        leaf["size"] = %newRaw.len
        writeJsonAtomic(dest & ".leaf", leaf)
    except CatchableError:
      discard

proc checkpointEntries*(dir: string): JsonNode =
  ## Read a checkpoint manifest for diagnostics/CLI output.
  result = readManifest(dir)
