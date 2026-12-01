# Unit tests for sub-agent profiles and permission narrowing.

import std/[json, options, os, osproc, sequtils, sets, strutils, unittest]
import ../src/ni/[types, trust, subagent_profiles, jsonschema, worktree]

proc profileMarkdown(body: string, extra = ""): string =
  "---\ndescription: Reviews code\ntools: [read, grep, bash]\nmode: read-only\n" &
  "model: deepseek/deepseek-reasoner\nthinking: low\nmax_turns: 12\n" &
  "context: fork\nisolation: worktree\nbackground: true\nnetwork: false\n" &
  extra & "---\n" & body & "\n"

suite "Sub-agent profiles":
  test "built-in profiles are always available":
    let found = discoverSubagentProfiles(getTempDir() / "missing-agent-dir", getTempDir(), false)
    check findProfile(found.profiles, "general").isSome
    let explore = findProfile(found.profiles, "explore").get()
    check explore.mode == pmReadOnly
    check explore.tools == @["read", "grep", "find", "ls"]

  test "user profile fields parse and output schema loads":
    let root = getTempDir() / ("ni_profiles_" & $nowUnixMs())
    let agentDir = root / "agent"
    let profileDir = agentDir / "agents"
    createDir(profileDir)
    defer: removeDir(root)
    writeFile(profileDir / "schema.json", """{"type":"object","required":["findings"]}""")
    writeFile(profileDir / "reviewer.md", profileMarkdown("You review.",
      "output_schema: schema.json\n"))
    let found = discoverSubagentProfiles(agentDir, root / "ws", false)
    let profile = findProfile(found.profiles, "reviewer").get()
    check profile.description == "Reviews code"
    check profile.tools == @["read", "grep", "bash"]
    check profile.mode == pmReadOnly
    check profile.model == "deepseek/deepseek-reasoner"
    check profile.thinking == some(tlLow)
    check profile.maxTurns == 12
    check profile.context == scFork
    check profile.isolation == siWorktree
    check profile.background
    check not profile.network
    check profile.source == "user"
    check profile.outputSchema.isSome
    check profile.outputSchema.get()["required"].kind == JArray

  test "spawn is opt-in per profile":
    check not findProfile(discoverSubagentProfiles("", getTempDir(), false).profiles,
      "general").get().spawn
    let root = getTempDir() / ("ni_profiles_spawn_" & $nowUnixMs())
    let profileDir = root / "agent" / "agents"
    createDir(profileDir)
    defer: removeDir(root)
    writeFile(profileDir / "orchestrator.md", profileMarkdown("Orchestrate.",
      "spawn: true\n"))
    let found = discoverSubagentProfiles(root / "agent", root / "ws", false)
    check findProfile(found.profiles, "orchestrator").get().spawn
    check not findProfile(found.profiles, "explore").get().spawn

  test "invalid profiles are reported instead of silently ignored":
    let root = getTempDir() / ("ni_profiles_bad_" & $nowUnixMs())
    let profileDir = root / "agent" / "agents"
    createDir(profileDir)
    defer: removeDir(root)
    writeFile(profileDir / "broken.md", "---\ntools: [read]\n---\nbody\n")
    let found = discoverSubagentProfiles(root / "agent", root / "ws", false)
    check findProfile(found.profiles, "broken").isNone
    check found.diagnostics.len == 1
    check "description" in found.diagnostics[0]

  test "project profiles require trust and override user profiles":
    let root = getTempDir() / ("ni_profiles_project_" & $nowUnixMs())
    let agentDir = root / "agent"
    let ws = root / "ws"
    createDir(agentDir / "agents")
    createDir(ws / ".pi" / "agents")
    defer: removeDir(root)
    writeFile(agentDir / "agents" / "same.md", profileMarkdown("user body"))
    writeFile(ws / ".pi" / "agents" / "same.md", profileMarkdown("project body"))
    let untrusted = discoverSubagentProfiles(agentDir, ws, false)
    check findProfile(untrusted.profiles, "same").get().body == "user body"
    check hasProtectedProjectResources(ws)
    let trusted = discoverSubagentProfiles(agentDir, ws, true)
    check findProfile(trusted.profiles, "same").get().body == "project body"
    check findProfile(trusted.profiles, "same").get().source == "project"

  test "profile tools narrow the parent and support globs":
    let parent = toHashSet(["read", "grep", "find", "ls", "bash", "write",
      "mcp__github__list_issues", "spawn_agent"])
    var profile = AgentProfile(name: "review", tools: @["read", "mcp__github__*"])
    check effectiveTools(profile, parent) == @["read"]
    check toolAllowedByProfile(profile, "mcp__github__list_issues")
    profile.tools = @[]
    check "write" in effectiveTools(profile, parent)
    check "spawn_agent" notin effectiveTools(profile, parent)
    check toolAllowedByProfile(profile, "anything")

  test "effective mode only narrows and strict ceilings are read-only":
    let permissive = AgentProfile(name: "p", mode: pmPermissive)
    check effectiveSecurityMode(permissive, smBalanced) == smBalanced
    check not effectiveReadOnly(permissive, smBalanced)
    let balanced = AgentProfile(name: "b", mode: pmBalanced)
    check effectiveSecurityMode(balanced, smPermissive) == smBalanced
    let readOnly = AgentProfile(name: "r", mode: pmReadOnly)
    check effectiveSecurityMode(readOnly, smPermissive) == smStrict
    check effectiveReadOnly(readOnly, smPermissive)
    let inherit = AgentProfile(name: "i", mode: pmInherit)
    check effectiveSecurityMode(inherit, smStrict) == smStrict
    check effectiveReadOnly(inherit, smStrict)

  test "max turns are bounded by the parent and the hard cap":
    let profile = AgentProfile(name: "p", maxTurns: 40)
    check effectiveMaxTurns(profile, 100) == 40
    check effectiveMaxTurns(profile, 3) == 3
    check effectiveMaxTurns(profile, 0) == 1
    var huge = AgentProfile(name: "h", maxTurns: 1000)
    check effectiveMaxTurns(huge, 1000) == SubagentHardMaxTurns
    huge.maxTurns = 0
    check effectiveMaxTurns(huge, 100) == SubagentDefaultMaxTurns

suite "Structured reports":
  test "JSON Schema subset validates required fields, types, enums, and additional properties":
    let schema = parseJson("""
      {"type":"object","required":["findings","risk"],
       "properties":{
         "findings":{"type":"array","items":{"type":"string"}},
         "risk":{"type":"string","enum":["low","medium","high"]},
         "count":{"type":"integer","minimum":0}},
       "additionalProperties":false}
    """)
    let good = parseJson("""{"findings":["a","b"],"risk":"low","count":2}""")
    check validate(schema, good).len == 0 and isValid(schema, good)
    let missing = parseJson("""{"findings":["a"]}""")
    check validate(schema, missing).len == 1
    let badType = parseJson("""{"findings":"a","risk":"urgent","extra":true}""")
    let errors = validate(schema, badType)
    check errors.len >= 3
    check errors.anyIt("findings" in it)
    check errors.anyIt("risk" in it)
    check errors.anyIt("extra" in it)

  test "anyOf and fenced JSON extraction":
    let schema = parseJson("""{"anyOf":[{"type":"string"},{"type":"integer"}]}""")
    check isValid(schema, %"ok")
    check isValid(schema, %3)
    check not isValid(schema, %true)
    let fenced = extractJson("```json\n{\"findings\":[]}\n```")
    check fenced.value.isSome
    check fenced.value.get()["findings"].kind == JArray
    check extractJson("not json").value.isNone

suite "Worktree isolation":
  test "create, summarize, keep changed, and remove unchanged worktrees":
    if findExe("git").len == 0:
      skip()
    else:
      let root = getTempDir() / ("ni_worktree_" & $nowUnixMs())
      let repo = root / "repo"
      let agentDir = root / "agent"
      createDir(repo)
      createDir(agentDir)
      defer: removeDir(root)
      let init = execCmdEx(quoteShellCommand([findExe("git"), "-C", repo, "init", "-q"]))
      check init.exitCode == 0
      writeFile(repo / "file.txt", "base\n")
      discard execCmdEx(quoteShellCommand([findExe("git"), "-C", repo, "add", "file.txt"]))
      let nullDevice = when defined(windows): "NUL" else: "/dev/null"
      let commit = execCmdEx(quoteShellCommand([findExe("git"), "-C", repo,
        "-c", "user.name=Ni Test", "-c", "user.email=ni@example.invalid",
        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=" & nullDevice,
        "commit", "-qm", "base"]))
      check commit.exitCode == 0

      let changed = createWorktree(repo, agentDir, "session-1", "agent-1")
      check changed.ok
      check dirExists(changed.path)
      writeFile(changed.path / "file.txt", "changed\n")
      let summary = summarizeWorktree(changed.path, changed.baseCommit)
      check summary.changed
      check summary.diffStat.len > 0
      let kept = finalizeWorktree(repo, changed)
      check kept.changed
      check not kept.removed
      check dirExists(changed.path)

      let unchanged = createWorktree(repo, agentDir, "session-1", "agent-2")
      check unchanged.ok
      let removed = finalizeWorktree(repo, unchanged)
      check not removed.changed
      check removed.removed
      check not dirExists(unchanged.path)
