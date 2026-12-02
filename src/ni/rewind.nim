# File-level rewind: move a session's branch and put tracked files back.

import std/[json, options, os, sets, strutils, tables, tempfiles]
import ./[types, session, file_snapshots, trust, sha256, utf8, storage_paths]

type
  RewindActionKind* = enum
    raRestore = "restore"
    raDelete = "delete"
    raSkip = "skip"

  RewindAction* = object
    kind*: RewindActionKind
    path*: string
    displayPath*: string
    rel*: string
    targetHash*: string
    expectHash*: string
    targetExists*: bool
    expectExists*: bool
    mode*: int
    reason*: string

  RewindPlan* = object
    targetEntryId*: string
    actions*: seq[RewindAction]
    skipped*: seq[string]

  RewindFileStatus* = enum
    rfsPlanned = "planned"
    rfsRestored = "restored"
    rfsDeleted = "deleted"
    rfsSkipped = "skipped"
    rfsFailed = "failed"

  RewindFileResult* = object
    path*: string
    displayPath*: string
    reason*: string
    status*: RewindFileStatus

  RewindResult* = object
    targetEntryId*: string
    dryRun*: bool
    filesMoved*: bool
    branchMoved*: bool
    errorMessage*: string
    files*: seq[RewindFileResult]

  Side = object
    exists: bool
    hash: string

  Fold = object
    path: string
    rel: string
    base: Side
    current: Side
    want: Side
    mode: int
    seen: bool

proc sameSide(a, b: Side): bool =
  a.exists == b.exists and (not a.exists or a.hash == b.hash)

proc sideOf(exists: bool, hash: string): Side =
  Side(exists: exists, hash: (if exists: hash else: ""))

proc foldKey(record: FileChangeRecord): string =
  if record.rel.len > 0: "rel:" & record.rel else: "abs:" & record.path

proc addRecord(folds: var OrderedTable[string, Fold], record: FileChangeRecord, undo: bool) =
  let key = foldKey(record)
  var fold = folds.mgetOrPut(key, Fold(path: record.path, rel: record.rel))
  if record.path.len > 0:
    fold.path = record.path
  if record.rel.len > 0:
    fold.rel = record.rel
  let before = sideOf(record.existedBefore, record.beforeHash)
  let after = sideOf(record.existedAfter, record.afterHash)
  if not fold.seen:
    fold.base = before
    fold.current = before
    fold.want = before
    fold.seen = true
  if undo:
    fold.current = after
  else:
    fold.want = after
  if record.mode > 0:
    fold.mode = record.mode
  folds[key] = fold

proc resolvePath(sm: SessionManager, fold: Fold): string =
  if fold.rel.len > 0:
    safeCanonicalPath(sm.cwd / fold.rel)
  elif fold.path.len > 0:
    safeCanonicalPath(fold.path)
  else:
    ""

proc planRewind*(sm: SessionManager, store: FileSnapshotStore, targetEntryId: string): RewindPlan =
  ## Compute the undo/redo file changes for moving the branch to `targetEntryId`.
  if not sm.indexById.hasKey(targetEntryId):
    raise newException(ValueError, "Unknown session entry: " & targetEntryId)
  result.targetEntryId = targetEntryId

  let oldPath = sm.pathTo(sm.leafId)
  let targetPath = sm.pathTo(targetEntryId)
  var lca = 0
  while lca < oldPath.len and lca < targetPath.len and oldPath[lca].id == targetPath[lca].id:
    inc lca

  var undoIds = initHashSet[string]()
  for i in lca ..< oldPath.len:
    undoIds.incl(oldPath[i].id)
  var redoIds = initHashSet[string]()
  for i in lca ..< targetPath.len:
    redoIds.incl(targetPath[i].id)

  var undoRecords: seq[FileChangeRecord] = @[]
  var redoRecords: seq[FileChangeRecord] = @[]
  for record in store.loadIndex():
    if record.entryId in undoIds:
      undoRecords.add(record)
    elif record.entryId in redoIds:
      redoRecords.add(record)

  var folds = initOrderedTable[string, Fold]()
  for record in undoRecords:
    folds.addRecord(record, undo = true)
  for record in redoRecords:
    folds.addRecord(record, undo = false)

  for _, fold in folds:
    if not fold.seen or sameSide(fold.current, fold.want):
      continue
    let path = resolvePath(sm, fold)
    if path.len == 0 or not isPathWithinDir(sm.cwd, path):
      result.skipped.add((if fold.rel.len > 0: fold.rel else: fold.path) & ": outside the session workspace")
      continue
    var action = RewindAction(
      path: path,
      displayPath: (if fold.rel.len > 0: fold.rel else: fold.path),
      rel: fold.rel,
      targetHash: fold.want.hash,
      expectHash: fold.current.hash,
      targetExists: fold.want.exists,
      expectExists: fold.current.exists,
      mode: fold.mode
    )
    if fold.want.exists:
      if store.loadBlob(fold.want.hash).isNone:
        action.kind = raSkip
        action.reason = "missing snapshot blob"
        result.actions.add(action)
        result.skipped.add(action.displayPath & ": missing snapshot blob")
        continue
      action.kind = raRestore
    else:
      action.kind = raDelete
    result.actions.add(action)

proc hasBlockingFailure(res: RewindResult): bool =
  for file in res.files:
    if file.status == rfsFailed:
      return true

proc writeJournal(store: FileSnapshotStore, plan: RewindPlan): bool =
  try:
    createStorageDir(store.root)
    var actions = newJArray()
    for action in plan.actions:
      actions.add(%*{
        "kind": $action.kind,
        "path": action.path,
        "displayPath": action.displayPath,
        "rel": action.rel,
        "targetHash": action.targetHash,
        "expectHash": action.expectHash,
        "targetExists": action.targetExists,
        "expectExists": action.expectExists,
        "mode": action.mode,
        "reason": action.reason
      })
    let node = %*{
      "version": 1,
      "targetEntryId": plan.targetEntryId,
      "startedAt": nowIsoUtc(),
      "actions": actions
    }
    let path = storagePath(store.journalPath)
    let (f, temporary) = createTempFile(".ni-journal-", "", storagePath(store.root))
    try:
      try:
        f.write(encodeJsonUtf8(node))
        f.flushFile()
      finally:
        f.close()
      moveFile(temporary, path)
      return true
    finally:
      if fileExists(temporary):
        removeFile(temporary)
  except CatchableError:
    false

proc applyRewind*(sm: SessionManager, store: FileSnapshotStore, plan: RewindPlan,
                  force = false, dryRun = false, moveFiles = true): RewindResult =
  ## Apply a plan: restore/delete files, then move the session branch.
  result.targetEntryId = plan.targetEntryId
  result.dryRun = dryRun

  if dryRun:
    for action in plan.actions:
      result.files.add(RewindFileResult(
        path: action.path,
        displayPath: action.displayPath,
        reason: (if action.kind == raSkip: action.reason else: ""),
        status: (if action.kind == raSkip: rfsSkipped else: rfsPlanned)
      ))
    return

  if moveFiles and plan.actions.len > 0 and not writeJournal(store, plan):
    result.errorMessage = "Cannot write the rewind journal; no files were changed."
    return

  if moveFiles:
    for action in plan.actions:
      var fileResult = RewindFileResult(path: action.path, displayPath: action.displayPath)
      if action.kind == raSkip:
        fileResult.status = rfsSkipped
        fileResult.reason = action.reason
        result.files.add(fileResult)
        continue

      let nativePath = storagePath(action.path)
      let currentExists = fileExists(nativePath)
      var conflict = currentExists != action.expectExists
      if not conflict and currentExists:
        try:
          conflict = sha256Hex(readFile(nativePath)) != action.expectHash
        except CatchableError:
          conflict = true
      if conflict and not force:
        fileResult.status = rfsSkipped
        fileResult.reason = "file changed since Ni last wrote it (use --force to overwrite)"
        result.files.add(fileResult)
        continue

      if action.kind == raRestore:
        let blob = store.loadBlob(action.targetHash)
        if blob.isNone:
          fileResult.status = rfsSkipped
          fileResult.reason = "missing snapshot blob"
        elif restoreFile(action.path, blob.get, action.mode):
          fileResult.status = rfsRestored
        else:
          fileResult.status = rfsFailed
          fileResult.reason = "could not restore file"
      else:
        try:
          if fileExists(nativePath):
            removeFile(nativePath)
          fileResult.status = rfsDeleted
        except CatchableError as e:
          fileResult.status = rfsFailed
          fileResult.reason = e.msg
      result.files.add(fileResult)

  if sm.branchTo(plan.targetEntryId):
    result.branchMoved = true
    result.filesMoved = moveFiles and plan.actions.len > 0
  else:
    result.errorMessage = "Could not move the session branch to " & plan.targetEntryId
    return

  if moveFiles and not hasBlockingFailure(result):
    store.clearRewindJournal()

proc planSummary*(plan: RewindPlan): string =
  var restored = 0
  var deleted = 0
  var skipped = 0
  for action in plan.actions:
    case action.kind
    of raRestore: inc restored
    of raDelete: inc deleted
    of raSkip: inc skipped
  var parts: seq[string] = @[]
  if restored > 0: parts.add($restored & " restored")
  if deleted > 0: parts.add($deleted & " deleted")
  if skipped > 0: parts.add($skipped & " skipped")
  if plan.skipped.len > 0: parts.add($plan.skipped.len & " not tracked")
  if parts.len == 0: "no file changes" else: parts.join(", ")

proc resultToJson*(res: RewindResult): JsonNode =
  var files = newJArray()
  for file in res.files:
    files.add(%*{
      "path": file.path,
      "displayPath": file.displayPath,
      "status": $file.status,
      "reason": file.reason
    })
  result = %*{
    "entryId": res.targetEntryId,
    "dryRun": res.dryRun,
    "filesMoved": res.filesMoved,
    "branchMoved": res.branchMoved,
    "error": res.errorMessage,
    "files": files
  }

proc planToJson*(plan: RewindPlan): JsonNode =
  var actions = newJArray()
  for action in plan.actions:
    actions.add(%*{
      "kind": $action.kind,
      "path": action.path,
      "displayPath": action.displayPath,
      "rel": action.rel,
      "targetExists": action.targetExists,
      "expectExists": action.expectExists,
      "reason": action.reason
    })
  result = %*{
    "entryId": plan.targetEntryId,
    "actions": actions,
    "skipped": plan.skipped
  }
