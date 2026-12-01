# Git worktree isolation for sub-agents.

import std/[os, strtabs, strutils]
import ./[tools]

type
  WorktreeInfo* = object
    ok*: bool
    path*: string
    branch*: string
    baseCommit*: string
    error*: string

  WorktreeSummary* = object
    changed*: bool
    commits*: seq[string]
    diffStat*: string
    removed*: bool
    error*: string

proc currentEnv(): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value

proc sanitizeSegment(value: string): string =
  for ch in value:
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}:
      result.add(ch)
    else:
      result.add('-')
  if result.len == 0:
    result = "x"

proc runGit(cwd: string, args: openArray[string]): tuple[output: string, code: int] =
  let res = runProcessCapture("git", args, cwd, currentEnv(), 30, nil)
  (res.output, res.exitCode)

proc createWorktree*(repoCwd, agentDir, sessionId, jobId: string): WorktreeInfo =
  ## Create <agentDir>/worktrees/<session>/<job> on branch ni/<session>/<job>.
  if findExe("git").len == 0:
    return WorktreeInfo(ok: false, error: "git is not available")
  let inside = runGit(repoCwd, @["rev-parse", "--is-inside-work-tree"])
  if inside.code != 0 or inside.output.strip() != "true":
    return WorktreeInfo(ok: false, error: "isolation worktree requires a Git worktree")
  let base = runGit(repoCwd, @["rev-parse", "HEAD"])
  if base.code != 0:
    return WorktreeInfo(ok: false, error: "cannot resolve the current commit")
  let sessionPart = sanitizeSegment(sessionId)
  let jobPart = sanitizeSegment(jobId)
  let path = agentDir / "worktrees" / sessionPart / jobPart
  let branch = "ni/" & sessionPart & "/" & jobPart
  createDir(parentDir(path))
  let added = runGit(repoCwd, @["worktree", "add", "-b", branch, path, base.output.strip()])
  if added.code != 0:
    return WorktreeInfo(ok: false, error: added.output.strip())
  WorktreeInfo(ok: true, path: path, branch: branch, baseCommit: base.output.strip())

proc summarizeWorktree*(path, baseCommit: string): WorktreeSummary =
  if path.len == 0 or not dirExists(path):
    return WorktreeSummary(error: "worktree is missing")
  let status = runGit(path, @["status", "--porcelain"])
  if status.code != 0:
    return WorktreeSummary(error: status.output.strip())
  result.changed = status.output.strip().len > 0
  if baseCommit.len > 0:
    let commits = runGit(path, @["log", "--oneline", baseCommit & "..HEAD"])
    if commits.code == 0:
      for line in commits.output.splitLines():
        if line.strip().len > 0:
          result.commits.add(line.strip())
    let diff = runGit(path, @["diff", "--stat", baseCommit])
    if diff.code == 0:
      result.diffStat = diff.output.strip()

proc removeWorktree*(repoCwd, path, branch: string) =
  discard runGit(repoCwd, @["worktree", "remove", "--force", path])
  if branch.len > 0:
    discard runGit(repoCwd, @["branch", "-D", branch])

proc finalizeWorktree*(repoCwd: string, info: WorktreeInfo,
                       keepIfChanged = true): WorktreeSummary =
  ## Keep a changed worktree for review; remove an unchanged one.
  if not info.ok or info.path.len == 0:
    return WorktreeSummary(error: info.error)
  result = summarizeWorktree(info.path, info.baseCommit)
  if result.error.len > 0:
    return
  if not result.changed and not keepIfChanged:
    removeWorktree(repoCwd, info.path, info.branch)
    result.removed = true
  elif not result.changed and keepIfChanged:
    # An unchanged worktree carries no review value; clean it up.
    removeWorktree(repoCwd, info.path, info.branch)
    result.removed = true
