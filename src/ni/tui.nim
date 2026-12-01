# Interactive Docked TUI (persistent bottom input bar, live status border, searchable /model selector, streaming Markdown), print & JSONL modes.

import std/[algorithm, json, monotimes, options, os, sequtils, sets, strutils, tables, times]
from std/unicode import toLower
import ./[types, config, trust, provider, tools, skills, mcp, session, agent, brand, terminal_io, keybindings, editor, markdown, viewport, utf8, release_info, herdr, workspace_diff, subagents, subagent_profiles, file_snapshots, rewind]

type
  DockViewport* = ref object
    rt*: AgentRuntime
    ed*: InputEditor
    transcript*: Transcript
    followUpKeys: set[KeyKind]
    gitBranch*: string
    workingPhase: string
    workingDetail: string
    workingStarted: MonoTime
    drawnWorkingSecond: int64
    contextRevision: tuple[session: SessionManager, leafId: string, config: ConfigBundle, window: int]
    contextPct: int
    activeTailLines*: seq[string]
    queuedShellCommands: seq[string]
    mouseSelection: Option[ScreenSelection]
    drawnFrame: seq[string]
    drawnCaret: EditorCaret
    drawnSize: tuple[cols: int, rows: int]
    drawnHistory: tuple[rows, endLine: int]
    paintPending: bool
    nextPaint: MonoTime
    pendingKey: Option[KeyEvent]
    suspended*: bool
    fullScreen*: bool

  ModelPickResult = object
    cancelled: bool
    chosenModel: ModelConfig
    saveAsDefault: bool

var activeRunAbort: AbortFlag = nil
var sigintCount = 0

proc installCtrlCHandler() =
  setControlCHook(proc() {.noconv.} =
    if not activeRunAbort.isNil and not activeRunAbort.aborted:
      activeRunAbort.aborted = true
      sigintCount = 0
    else:
      inc sigintCount
      if sigintCount >= 2:
        exitFullScreen()
        exitRawTerminalMode()
        restoreTerminal()
        quit(130)
  )

# Git branch & editor command / model autocomplete helpers

proc detectGitBranch*(cwd: string): string =
  ## Fast `.git/HEAD` check without spawning git subprocesses.
  var cur = normalizedPath(cwd)
  while cur.len > 0:
    let gitEntry = cur / ".git"
    if dirExists(gitEntry) and fileExists(gitEntry / "HEAD"):
      try:
        let headTxt = readFile(gitEntry / "HEAD").strip()
        if headTxt.startsWith("ref: refs/heads/"):
          return headTxt[16 .. ^1]
        if headTxt.len >= 7:
          return headTxt[0 ..< 7]
      except CatchableError:
        discard
      break
    elif fileExists(gitEntry):
      try:
        let first = readFile(gitEntry).strip()
        if first.startsWith("gitdir:"):
          let gdir = resolvePathFrom(first[7 .. ^1].strip(), cur)
          if fileExists(gdir / "HEAD"):
            let headTxt = readFile(gdir / "HEAD").strip()
            if headTxt.startsWith("ref: refs/heads/"):
              return headTxt[16 .. ^1]
            if headTxt.len >= 7:
              return headTxt[0 ..< 7]
      except CatchableError:
        discard
      break
    let p = parentDir(cur)
    if p == cur or p.len == 0:
      break
    cur = p
  ""

proc buildSlashCommandDefs*(rt: AgentRuntime): seq[SlashCommandDef] =
  ## Assemble built-in slash commands, `/skill:<name>` skills, and `/<template>` prompt templates for autocomplete.
  result = @[
    SlashCommandDef(name: "model", argumentHint: "[provider/model]", description: "Search & switch model (configured providers)", source: "builtin"),
    SlashCommandDef(name: "thinking", argumentHint: "[level]", description: "Set reasoning level (off, low, medium, high, xhigh, max)", source: "builtin"),
    SlashCommandDef(name: "copy", argumentHint: "[last|code|diff|<N>]", description: "Copy last reply, fenced code block, or edit diff", source: "builtin"),
    SlashCommandDef(name: "diff", description: "Show staged, unstaged, and untracked workspace changes", source: "builtin"),
    SlashCommandDef(name: "search", argumentHint: "[query]", description: "Search the full active conversation", source: "builtin"),
    SlashCommandDef(name: "new", description: "Start a brand-new session", source: "builtin"),
    SlashCommandDef(name: "resume", description: "Select and resume a saved session", source: "builtin"),
    SlashCommandDef(name: "tree", description: "Navigate session tree and switch branches", source: "builtin"),
    SlashCommandDef(name: "rewind", argumentHint: "[entryId]", description: "Rewind conversation and tracked files", source: "builtin"),
    SlashCommandDef(name: "agents", argumentHint: "[list|stop <id>|report <id>]", description: "List, stop, or inspect subagents", source: "builtin"),
    SlashCommandDef(name: "fork", argumentHint: "[entryId]", description: "Fork conversation into a new session", source: "builtin"),
    SlashCommandDef(name: "export", argumentHint: "[path.html|path.md|path.jsonl]", description: "Export active session transcript", source: "builtin"),
    SlashCommandDef(name: "compact", description: "Summarize older turns to free context tokens", source: "builtin"),
    SlashCommandDef(name: "clear", description: "Reset to a clean root conversation branch", source: "builtin"),
    SlashCommandDef(name: "session", description: "Show session ID, file path, token usage, and cost", source: "builtin"),
    SlashCommandDef(name: "name", argumentHint: "<title>", description: "Set display title for the current session", source: "builtin"),
    SlashCommandDef(name: "skills", description: "List discovered Agent Skills", source: "builtin"),
    SlashCommandDef(name: "prompts", description: "List discovered Markdown prompt templates", source: "builtin"),
    SlashCommandDef(name: "mcp", argumentHint: "[list|reconnect|login|logout|enable|disable]", description: "Inspect and manage MCP servers", source: "builtin"),
    SlashCommandDef(name: "tools", argumentHint: "[+name|-name]", description: "List active tools or enable/disable tools", source: "builtin"),
    SlashCommandDef(name: "trust", argumentHint: "[allow|deny|status]", description: "Inspect or update project trust", source: "builtin"),
    SlashCommandDef(name: "login", argumentHint: "[provider]", description: "Save API key into ~/.pi/agent/auth.json", source: "builtin"),
    SlashCommandDef(name: "logout", argumentHint: "[provider]", description: "Remove stored credential from auth.json", source: "builtin"),
    SlashCommandDef(name: "reload", description: "Reload settings, models-store, skills, prompts, and MCP", source: "builtin"),
    SlashCommandDef(name: "hotkeys", description: "Show keyboard shortcuts for the TUI input editor", source: "builtin"),
    SlashCommandDef(name: "help", description: "Show available slash commands and tips", source: "builtin"),
    SlashCommandDef(name: "quit", description: "Exit ni", source: "builtin")
  ]
  if rt.cfg.settings.enableSkillCommands:
    for sk in rt.skills:
      result.add(SlashCommandDef(
        name: "skill:" & sk.name,
        argumentHint: "[args]",
        description: sk.description,
        source: "skill"
      ))
  for tpl in rt.promptTemplates:
    result.add(SlashCommandDef(
      name: tpl.name,
      argumentHint: tpl.argumentHint,
      description: "[prompt] " & tpl.description,
      source: "prompt"
    ))

proc buildModelAutocompleteItems*(rt: AgentRuntime): seq[AutocompleteItem] =
  ## Build inline `/model <Tab>` autocomplete items from configured providers (plus built-ins).
  let entries = rt.providerRegistry.listSelectableModels(rt.cfg, rt.cliApiKey, includeUnconfigured = true)
  for (m, isCfg) in entries:
    let full = m.provider & "/" & m.id
    let tag = if isCfg: "" else: " (no key)"
    result.add(AutocompleteItem(
      display: full,
      insertText: full,
      description: m.name & " · ctx " & formatCompactCount(m.contextWindow) & tag,
      isDirectory: false,
      score: (if isCfg: 100 else: 10)
    ))

proc estimateEditorContextPct(rt: AgentRuntime): int =
  let (msgs, _, _) = rt.session.buildActiveContext()
  if rt.currentModel.contextWindow > 0 and msgs.len > 0:
    let estTok = estimateContextTokens(rt.runtimeSystemPrompt(), msgs)
    clamp((estTok * 100) div rt.currentModel.contextWindow, 1, 100)
  else:
    0

proc buildEditorStatus*(rt: AgentRuntime, gitBranch: string, workingStatus = "", contextPct = -1): EditorStatusInfo =
  let u = rt.session.totalUsage
  let isSub = rt.currentModel.provider == "kimi-coding" or
              (rt.cfg.auth.hasKey(rt.currentModel.provider) and rt.cfg.auth[rt.currentModel.provider].kind == ckOAuth)

  var queued: seq[string] = @[]
  for prompt in rt.steeringQueue: queued.add(prompt.text)
  for prompt in rt.followUpQueue: queued.add(prompt.text)

  EditorStatusInfo(
    cwd: rt.cfg.cwd,
    gitBranch: gitBranch,
    sessionName: rt.session.displayName,
    modelLabel: rt.currentModel.id,
    thinkingLabel: (if rt.currentModel.reasoning: $rt.thinkingLevel else: "off"),
    contextPct: (if contextPct >= 0: contextPct else: rt.estimateEditorContextPct()),
    contextWindow: rt.currentModel.contextWindow,
    inputTokens: u.inputTokens,
    outputTokens: u.outputTokens,
    cacheReadTokens: u.cacheReadTokens,
    totalTokens: u.totalTokens,
    costUsd: u.costTotal,
    isSubscription: isSub,
    workingStatus: workingStatus,
    queuedMessages: queued
  )

# Persistent Docked Viewport Manager (keeps input box + status footer anchored at bottom at all times)

proc newDockViewport*(rt: AgentRuntime, ed: InputEditor, noAltScreen = false): DockViewport =
  DockViewport(
    rt: rt,
    ed: ed,
    transcript: newTranscript(),
    followUpKeys: loadFollowUpKeys(rt.cfg.agentDir),
    gitBranch: detectGitBranch(rt.cfg.cwd),
    fullScreen: not noAltScreen and supportsFullScreen()
  )

proc isDockedActive(vp: DockViewport): bool =
  not vp.isNil and vp.fullScreen and not vp.suspended

proc setWorkingStatus(vp: DockViewport, phase = "", detail = "") =
  vp.workingPhase = phase
  vp.workingDetail = detail

const FrameIntervalMs = 17

proc elapsedWorkingSeconds(vp: DockViewport): int64 =
  (getMonoTime() - vp.workingStarted).inSeconds

proc formatWorkingStatus(vp: DockViewport, elapsedSeconds: int64): string =
  if vp.workingPhase.len == 0:
    return ""
  if vp.workingPhase == "Interrupting":
    return styleYellow("Interrupting…")
  let interruptHint = if activeRunAbort.isNil: "" else: " · Esc to interrupt"
  styleCyan("• " & vp.workingPhase) & styleDim(" (" & $elapsedSeconds & "s" & interruptHint & ")" &
    (if vp.workingDetail.len > 0: " · " & vp.workingDetail else: ""))

proc paintScreen(vp: DockViewport) =
  ## Compose and paint one full frame: scrollable transcript above, input box + status line pinned to the bottom.
  if vp.isNil or not vp.isDockedActive():
    return
  let (cols, rows) = terminalSize()
  let full = cols != vp.drawnSize.cols or rows != vp.drawnSize.rows
  if full:
    vp.drawnFrame.setLen(0)
    vp.mouseSelection = none(ScreenSelection)
  let rt = vp.rt
  let revision = (rt.session, rt.session.leafId, rt.cfg, rt.currentModel.contextWindow)
  if revision != vp.contextRevision:
    vp.contextPct = rt.estimateEditorContextPct()
    vp.contextRevision = revision
  let second = if vp.workingPhase.len > 0: vp.elapsedWorkingSeconds() else: 0'i64
  var status = buildEditorStatus(rt, vp.gitBranch, vp.formatWorkingStatus(second), vp.contextPct)
  status.queuedMessages.add(vp.queuedShellCommands)
  var caret: EditorCaret
  var frame = vp.transcript.composeScreen(vp.ed, status, cols, rows, addr caret)
  if vp.mouseSelection.isSome:
    frame.highlightSelection(vp.mouseSelection.get)
  let history = vp.transcript.historyView()
  let scrollRows = if history.rows == vp.drawnHistory.rows:
    history.endLine - vp.drawnHistory.endLine else: 0
  var output = ""
  if full and vp.drawnSize.cols > 0:
    output.add("\x1b[2J")
  output.add(paintDiff(vp.drawnFrame, frame, fullRepaint = full,
    historyRows = history.rows, scrollRows = scrollRows))
  when defined(windows):
    # Keep the console's own caret at the editor position for IME composition.
    if output.len > 0 or caret != vp.drawnCaret:
      output.add("\x1b[" & $(caret.row + 1) & ";" & $(caret.col + 1) & "H")
  vp.drawnCaret = caret
  if output.len > 0:
    # Keep wide glyphs from wrapping into adjacent rows during a diff repaint.
    writeSyncOutput("\x1b[?7l" & output & "\x1b[?7h")
  vp.drawnFrame = frame
  vp.drawnSize = (cols, rows)
  vp.drawnHistory = history
  vp.drawnWorkingSecond = second

proc flushPaint(vp: DockViewport, immediate = false) =
  if vp.isDockedActive() and vp.paintPending and (immediate or getMonoTime() >= vp.nextPaint):
    vp.paintPending = false
    vp.paintScreen()
    vp.nextPaint = getMonoTime() + initDuration(milliseconds = FrameIntervalMs)

proc redrawDock*(vp: DockViewport, commitLinesFirst: openArray[string] = []) =
  ## Update transcript state and request one repaint at the next frame boundary.
  if vp.isNil:
    return
  if not vp.fullScreen:
    for cl in commitLinesFirst:
      stdout.writeLine(cl)
    if commitLinesFirst.len > 0:
      stdout.flushFile()
    return
  vp.transcript.addLines(commitLinesFirst)
  vp.transcript.setTail(vp.activeTailLines)
  vp.paintPending = true
  vp.flushPaint()

proc refreshWorkingPaint(vp: DockViewport) =
  if terminalSize() != vp.drawnSize or
      (vp.workingPhase.len > 0 and vp.elapsedWorkingSeconds() != vp.drawnWorkingSecond):
    vp.redrawDock()
  vp.flushPaint()

proc suspendDock*(vp: DockViewport) =
  ## Clear the fixed layout so a modal selector (`/model`, `ask_question`, `/login`) can render from the top.
  if vp.isNil or vp.suspended:
    return
  if vp.isDockedActive():
    clearFullScreen()
  vp.drawnFrame.setLen(0)
  vp.mouseSelection = none(ScreenSelection)
  vp.suspended = true

proc resumeDock*(vp: DockViewport) =
  ## Re-anchor the transcript viewport and the docked input box after a modal closes.
  if vp.isNil:
    return
  vp.suspended = false
  vp.gitBranch = detectGitBranch(vp.rt.cfg.cwd)
  vp.drawnFrame.setLen(0)
  vp.redrawDock()
  vp.flushPaint(immediate = true)

proc applyScrollKey*(vp: DockViewport, ev: KeyEvent): bool =
  ## Handle transcript scrolling keys; returns true when the key was consumed.
  if vp.isNil or not vp.fullScreen or vp.suspended:
    return false
  case ev.kind
  of kkPageUp, kkPageDown:
    let page = max(1, terminalSize().rows - 8)
    vp.transcript.scrollBy(if ev.kind == kkPageUp: page else: -page)
  of kkScrollUp:
    vp.transcript.scrollBy(3)
  of kkScrollDown:
    vp.transcript.scrollBy(-3)
  of kkHome:
    if vp.transcript.atBottom(): return false
    vp.transcript.scrollToTop()
  of kkEnd:
    if vp.transcript.atBottom(): return false
    vp.transcript.scrollToBottom()
  else:
    return false
  true

proc pollDockKey(vp: DockViewport, timeoutMs: int): Option[KeyEvent] =
  if vp.pendingKey.isSome:
    result = vp.pendingKey
    vp.pendingKey = none(KeyEvent)
  else:
    result = pollRawKeyNonBlocking(timeoutMs)

proc handleDockKey(vp: DockViewport, ev: KeyEvent): Option[EditorOutcome] =
  if ev.kind in {kkMousePress, kkMouseDrag, kkMouseRelease, kkMouseOther}:
    if vp.isDockedActive() and vp.drawnFrame.len > 0:
      let point: ScreenPoint = (clamp(ev.mouse.row, 0, vp.drawnFrame.high),
                                clamp(ev.mouse.col, 0, vp.drawnSize.cols - 1))
      case ev.kind
      of kkMousePress:
        vp.mouseSelection = some(ScreenSelection(anchor: point, head: point))
      of kkMouseDrag, kkMouseRelease:
        if vp.mouseSelection.isSome:
          var selection = vp.mouseSelection.get
          let moved = selection.anchor != selection.head
          selection.head = point
          if ev.kind == kkMouseDrag:
            vp.mouseSelection = some(selection)
          else:
            vp.mouseSelection = none(ScreenSelection)
            if moved or selection.anchor != selection.head:
              discard copyToClipboard(vp.drawnFrame.selectedText(selection, vp.drawnCaret))
      else: discard
    return none(EditorOutcome)
  if vp.applyScrollKey(ev):
    vp.mouseSelection = none(ScreenSelection)
    if ev.kind in {kkScrollUp, kkScrollDown}:
      # Trackpads can send many wheel reports per frame. Keep the first
      # non-wheel key for the normal input loop.
      let deadline = getMonoTime() + initDuration(milliseconds = 12)
      for _ in 1 ..< 64:
        let remaining = max(0, (deadline - getMonoTime()).inMilliseconds).int
        let next = pollRawKeyNonBlocking(remaining)
        if next.isNone:
          break
        if next.get.kind notin {kkScrollUp, kkScrollDown}:
          vp.pendingKey = next
          break
        discard vp.applyScrollKey(next.get)
    return none(EditorOutcome)
  if ev.kind == kkCtrlL and vp.isDockedActive():
    vp.drawnFrame.setLen(0)
    return none(EditorOutcome)
  vp.ed.handleKeyEvent(ev)

proc printAboveDock*(vp: DockViewport, lines: openArray[string]) =
  ## Commit one or more rendered rows into the transcript as a notice block.
  if vp.isNil:
    return
  if vp.fullScreen:
    discard vp.transcript.beginSegment(segNotice)
    vp.redrawDock(lines)
    return
  for line in lines:
    stdout.writeLine(line)
  stdout.flushFile()

proc printAboveDock*(vp: DockViewport, text: string) =
  ## Commit a multi-line message permanently into the transcript above the docked input bar.
  if vp.isNil:
    return
  vp.printAboveDock(text.replace("\r\n", "\n").split('\n'))

proc renderUserPromptBlock*(displayText: string, cols: int): seq[string] =
  ## Format a submitted user prompt with a subtle left accent bar so user turns stand out clearly in scrollback.
  let bar = styleCyan("┃ ")
  let promptMark = styleBold(styleCyan("❯ "))
  let rawLines = displayText.replace("\r\n", "\n").split('\n')
  for idx, rl in rawLines.pairs:
    let firstPfx = if idx == 0: bar & promptMark else: bar & "  "
    let contPfx = bar & "  "
    let styled = if idx == 0: styleBold(rl) else: rl
    for wl in wrapAnsiText(styled, max(24, cols - 2), firstIndent = firstPfx, contIndent = contPfx):
      result.add(wl)
  result.add("")

proc promptTitle(displayText: string): string =
  ## First meaningful prompt line, used for the pinned transcript header.
  for line in displayText.replace("\r\n", "\n").split('\n'):
    let trimmed = line.strip()
    if trimmed.len > 0:
      return truncateVisible(trimmed, 64, ellipsis = "…")
  ""

proc promptEchoText(displayText: string): string =
  ## Whole prompt collapsed onto one line for the pinned gray echo row.
  let flat = displayText.replace("\r\n", "\n").replace("\t", "  ")
    .replace('\n', ' ').strip()
  truncateVisible(stripAnsi(flat), 4096, ellipsis = "")

proc beginUserTurn*(vp: DockViewport, displayText: string, cols: int) =
  ## Start a new user message block in the transcript and render its prompt rows.
  if vp.isNil:
    return
  discard vp.transcript.beginSegment(segUser, promptTitle(displayText),
    prompt = promptEchoText(displayText))
  vp.redrawDock(renderUserPromptBlock(displayText, cols))

# Diff & tool call formatting

proc summarizeToolArgs(name: string, args: JsonNode): string =
  if args.isNil or args.kind != JObject:
    return ""
  case name
  of "read", "write", "edit":
    args{"path"}.getStr("")
  of "bash", "powershell":
    let c = args{"command"}.getStr("").strip().replace("\n", " ")
    if c.len > 72: c[0 ..< 69] & "..." else: c
  of "grep", "find":
    args{"pattern"}.getStr("") & (if args.hasKey("path"): " in " & args{"path"}.getStr("") else: "")
  of "ls":
    args{"path"}.getStr(".")
  of "tool_search":
    args{"query"}.getStr("")
  of "ask_question":
    let qs = args{"questions"}
    if not qs.isNil and qs.kind == JArray and qs.len > 0:
      $qs.len & " question(s)"
    else:
      "question"
  else:
    let s = $args
    if s.len > 72: s[0 ..< 69] & "..." else: s

proc formatColoredDiffLines*(diff: string, width = 0): seq[string] =
  ## Format unified diff lines with colored +/- styling.
  for raw in diff.splitLines():
    let line = if width > 0: fitScreenRow(stripAnsi(raw), high(int)) else: raw
    let styled =
      if line.startsWith("+++") or line.startsWith("---"): styleBold(line)
      elif line.startsWith("@@"): styleCyan(line)
      elif line.startsWith("+"): styleGreen(line)
      elif line.startsWith("-"): styleRed(line)
      else: styleDim(line)
    if width > 0:
      result.add(wrapAnsiText(styled, width, firstIndent = "  ", contIndent = "    "))
    else:
      result.add("  " & styled)

proc renderColoredDiff*(diff: string) =
  for l in formatColoredDiffLines(diff):
    stdout.writeLine(l)

proc handleWorkspaceDiff(vp: DockViewport, abort: AbortFlag = nil,
                         onIdle: proc() {.closure.} = nil) =
  try:
    let sections = readWorkspaceDiff(vp.rt.cfg.cwd, vp.rt.security, abort, onIdle)
    let width = max(8, terminalSize().cols - 1)
    var lines = @[styleBold("  Workspace diff")]
    if sections.len == 0:
      lines.add("  No workspace changes.")
    for section in sections:
      lines.add("")
      lines.add("  " & styleBold(section.title))
      lines.add(formatColoredDiffLines(section.patch, width))
    lines.add("")
    if vp.fullScreen:
      let first = vp.transcript.totalLines()
      discard vp.transcript.beginSegment(segNotice, "Workspace diff")
      vp.transcript.addLines(lines)
      vp.transcript.revealLine(first)
      vp.redrawDock()
    else:
      vp.printAboveDock(lines)
  except CatchableError as error:
    if not abort.isNil and abort.aborted:
      vp.printAboveDock("  " & styleYellow("Workspace diff cancelled."))
    else:
      let message = fitScreenRow(stripAnsi(error.msg), high(int))
      vp.printAboveDock("  " & styleRed("Could not read workspace diff: " & message))

proc indentLines(lines: openArray[string], pad = "  "): seq[string] =
  for l in lines:
    if l.len == 0: result.add("")
    else: result.add(pad & l)

proc renderThinkingLines(text: string, cols: int): seq[string] =
  let lines = text.strip().splitLines()
  for i, line in lines.pairs:
    let prefix = if i == 0: "  " & styleDim("💭 ") else: "     "
    result.add(wrapAnsiText(styleDim(line), max(28, cols - 4), firstIndent = prefix, contIndent = "     "))

proc restoreTranscript(vp: DockViewport, banner: openArray[string] = []) =
  let (cols, _) = terminalSize()
  vp.transcript = newTranscript()
  vp.activeTailLines.setLen(0)
  vp.transcript.addLines(banner)
  for entry in vp.rt.session.activeBranchEntries():
    if entry.kind == sekCompaction:
      discard vp.transcript.beginSegment(segNotice, "Context compacted", entry.id)
      vp.transcript.addLines(@[styleMagenta("  ⟳ Conversation compacted"), ""])
    if entry.kind != sekMessage: continue
    let msg = entry.message
    case msg.role
    of mrUser:
      let text = stripAnsi(collectText(msg.userBlocks))
      discard vp.transcript.beginSegment(segUser, promptTitle(text), entry.id,
        prompt = promptEchoText(text))
      vp.transcript.addLines(renderUserPromptBlock(text, cols))
    of mrAssistant:
      let thinking = stripAnsi(collectThinking(msg.assistantBlocks))
      if thinking.len > 0 and not vp.rt.cfg.settings.hideThinkingBlock:
        discard vp.transcript.beginSegment(segThinking, entryId = entry.id)
        vp.transcript.addLines(renderThinkingLines(thinking, cols) & @[""])
      let text = stripAnsi(collectText(msg.assistantBlocks))
      if text.len > 0:
        discard vp.transcript.beginSegment(segAssistant, msg.model, entry.id)
        vp.transcript.addLines(indentLines(renderMarkdown(text, max(20, cols - 4))) & @[""])
      for call in collectToolCalls(msg.assistantBlocks):
        discard vp.transcript.beginSegment(segTool, call.name, entry.id)
        let args = stripAnsi(summarizeToolArgs(call.name, call.arguments))
        vp.transcript.addLines(@["  " & styleCyan("● " & stripAnsi(call.name)) & (if args.len > 0: " " & styleDim(args) else: "")])
      if msg.errorMessage.len > 0:
        discard vp.transcript.beginSegment(segNotice, entryId = entry.id)
        vp.transcript.addLines(@[styleRed("  ✗ " & stripAnsi(msg.errorMessage))])
    of mrToolResult:
      if msg.isError:
        let output = stripAnsi(collectText(msg.resultBlocks)).splitLines()
        if output.len > 0:
          discard vp.transcript.beginSegment(segTool, msg.toolName, entry.id)
          vp.transcript.addLines(@["    " & styleRed("✗ " & output[0])])
      elif msg.diff.len > 0:
        discard vp.transcript.beginSegment(segTool, msg.toolName, entry.id)
        vp.transcript.addLines(formatColoredDiffLines(stripAnsi(msg.diff)))
      else:
        let states = subagentResultSummary(msg.toolName, ToolOutput(content: msg.resultBlocks))
        if states.len > 0:
          discard vp.transcript.beginSegment(segTool, msg.toolName, entry.id)
          for state in states: vp.transcript.addLines([styleDim("    " & state)])
    of mrSystem:
      discard
  if vp.fullScreen: vp.redrawDock()
  else: vp.redrawDock(vp.transcript.lines)

type ConversationSearchItem* = object
  entryId*: string
  option*: QuestionOption

proc conversationSearchItems*(session: SessionManager): seq[ConversationSearchItem] =
  let branch = session.activeBranchEntries()
  for i in countdown(branch.high, 0):
    let entry = branch[i]
    var label, body: string
    case entry.kind
    of sekCompaction:
      label = "Summary"
      body = entry.summary
    of sekMessage:
      let message = entry.message
      case message.role
      of mrUser:
        label = "User"
        body = collectText(message.userBlocks)
      of mrAssistant:
        label = "Assistant"
        body = collectText(message.assistantBlocks)
        for call in collectToolCalls(message.assistantBlocks):
          body.add("\n" & call.name & " " & $call.arguments)
        if message.errorMessage.len > 0: body.add("\n" & message.errorMessage)
      of mrToolResult:
        label = "Tool · " & message.toolName
        body = collectText(message.resultBlocks)
        if message.diff.len > 0: body.add("\n" & message.diff)
      of mrSystem: continue
    else: continue
    body = stripAnsi(replaceInvalidUtf8(body)).strip()
    if body.len > 0:
      result.add(ConversationSearchItem(entryId: entry.id,
        option: QuestionOption(label: label & " · #" & $(i + 1), description: body)))

proc searchLineScore(line, phrase: string, terms: openArray[string]): int =
  let folded = strutils.splitWhitespace(toLower(stripAnsi(line))).join(" ")
  if phrase in folded: return terms.len + 1
  for term in terms:
    if term in folded: inc result

proc visibleSearchLine(t: Transcript, entryId: string, terms: openArray[string]): int =
  let phrase = terms.join(" ")
  result = -1
  for i, line in t.lines:
    let segment = t.segments[t.segmentAt(i)]
    if segment.entryId != entryId or segment.kind == segThinking: continue
    let score = searchLineScore(line, phrase, terms)
    if score > terms.len: return i
    if score == terms.len and result < 0: result = i

proc showConversationMatch(vp: DockViewport, item: ConversationSearchItem, query: string) =
  let terms = searchTerms(query)
  let phrase = terms.join(" ")
  let (cols, _) = terminalSize()
  let width = max(1, cols - 5)
  let body = item.option.description.splitLines()
  var matched = 0
  var best = 0
  for i, line in body:
    let score = searchLineScore(line, phrase, terms)
    if score > best:
      matched = i
      best = score
    if score > terms.len: break
  var lines = @[styleBold("  Conversation match · " & item.option.label)]
  for i in max(0, matched - 2) .. min(body.high, matched + 3):
    let preview = if i == matched: searchExcerpt(body[i], terms, width)
      else: truncateVisible(body[i], width)
    let content = fitScreenRow(preview, width)
    lines.add(if i == matched: "  " & styleCyan("› " & content) else: "    " & content)
  lines.add("")
  vp.transcript.scrollToBottom()
  vp.printAboveDock(lines)

proc pickSavedSession*(sessions: openArray[SessionSummaryInfo]): int =
  var options: seq[QuestionOption]
  for info in sessions:
    options.add(QuestionOption(label: info.displayName,
      description: info.id & " · " & $info.messageCount & " messages · " & info.timestamp))
  selectSearchableOption("Resume session", options)

proc runStopMessage(msg: AgentMessage, turnLimit: int): string =
  case msg.stopReason
  of srStop: ""
  of srLength: "Model response reached its output limit"
  of srTurnLimit: "Agent reached the limit of " & $turnLimit & (if turnLimit == 1: " turn" else: " turns")
  of srAborted: "Run cancelled"
  of srError: (if msg.errorMessage.len > 0: msg.errorMessage else: "Model request failed")
  of srToolUse: "Run ended before the model completed its response"

proc runExitCode(reason: StopReason): int =
  case reason
  of srStop: 0
  of srError, srToolUse: 1
  of srLength: 2
  of srTurnLimit: 3
  of srAborted: 130

proc usageDelta(after, before: Usage): Usage =
  Usage(
    inputTokens: max(0, after.inputTokens - before.inputTokens),
    outputTokens: max(0, after.outputTokens - before.outputTokens),
    cacheReadTokens: max(0, after.cacheReadTokens - before.cacheReadTokens),
    cacheWriteTokens: max(0, after.cacheWriteTokens - before.cacheWriteTokens),
    totalTokens: max(0, after.totalTokens - before.totalTokens),
    costTotal: max(0.0, after.costTotal - before.costTotal))

proc formatUsageReceipt*(usage: Usage, elapsedMs: int64): string =
  ## One dim line after a run: this run's tokens, cache use, and cost.
  var parts: seq[string] = @[]
  if usage.inputTokens > 0:
    parts.add("↑" & formatCompactCount(usage.inputTokens))
  if usage.outputTokens > 0:
    parts.add("↓" & formatCompactCount(usage.outputTokens))
  if usage.cacheReadTokens > 0:
    parts.add("R" & formatCompactCount(usage.cacheReadTokens))
  if usage.cacheWriteTokens > 0:
    parts.add("W" & formatCompactCount(usage.cacheWriteTokens))
  if usage.costTotal > 0.0:
    parts.add("$" & formatFloat(usage.costTotal, ffDecimal, 3))
  if parts.len == 0:
    return ""
  if elapsedMs > 0:
    parts.add(formatFloat(elapsedMs.float / 1000.0, ffDecimal, 1) & "s")
  "  ↳ " & parts.join(" · ")

proc makeInteractiveEventPrinter*(hideThinking: bool, vp: DockViewport = nil): AgentEventCallback =
  ## Build a streaming terminal renderer (dock-aware when vp != nil; standalone fallback otherwise).
  if vp.isNil:
    var inThinking = false
    var inText = false
    var mdStream = newStreamMarkdownRenderer()
    return proc(ev: AgentEvent) =
      case ev.kind
      of aekTurnStart:
        inThinking = false
        inText = false
        mdStream = newStreamMarkdownRenderer()
      of aekStream:
        case ev.streamEvent.kind
        of sekThinkingDelta:
          if not hideThinking:
            if not inThinking:
              stdout.write(styleDim("💭 "))
              inThinking = true
            stdout.write(styleDim(ev.streamEvent.thinkingDelta))
            stdout.flushFile()
        of sekTextDelta:
          if inThinking:
            stdout.write("\n\n")
            inThinking = false
          inText = true
          mdStream.feedDelta(ev.streamEvent.textDelta)
        of sekError:
          if inText: mdStream.finishStream(); inText = false
          stdout.writeLine(styleRed("✗ " & ev.streamEvent.errorMsg))
        of sekRetryStart:
          stdout.writeLine(styleYellow("  ⟳ Retry " & $ev.streamEvent.retryAttempt & "/" &
            $ev.streamEvent.retryLimit & " in " &
            formatFloat(ev.streamEvent.retryDelayMs.float / 1000.0, ffDecimal, 1) & "s"))
        else: discard
      of aekToolStart:
        if inText: mdStream.finishStream(); inText = false
        let argSummary = summarizeToolArgs(ev.toolName, ev.toolArgs)
        stdout.writeLine(styleCyan("● " & ev.toolName) & (if argSummary.len > 0: " " & styleDim(argSummary) else: ""))
      of aekToolEnd:
        if ev.toolOutput.isError:
          stdout.writeLine("  " & styleRed("✗ " & collectText(ev.toolOutput.content).splitLines()[0]))
        elif ev.toolOutput.diff.len > 0:
          renderColoredDiff(ev.toolOutput.diff)
        for line in subagentResultSummary(ev.endToolName, ev.toolOutput):
          stdout.writeLine(styleDim("    " & line))
      of aekTurnEnd:
        if inText: mdStream.finishStream(); inText = false
      of aekNotice:
        stdout.writeLine(styleYellow("  " & ev.text))
      of aekRunEnd:
        if ev.finalMessage.stopReason in {srLength, srTurnLimit, srToolUse}:
          stdout.writeLine(styleYellow(runStopMessage(ev.finalMessage, ev.totalTurns)))
      else: discard

  # Docked TUI streaming printer: streams rendered Markdown & tool calls above the fixed bottom input bar
  var thinkingBuf = ""
  var inText = false
  var firstTurnSegment = 0
  var mdStream = newStreamMarkdownRenderer()

  proc flushThinkingAboveDock() =
    if thinkingBuf.strip().len > 0 and not hideThinking:
      let (cols, _) = terminalSize()
      vp.activeTailLines.setLen(0)
      discard vp.transcript.beginSegment(segThinking)
      vp.redrawDock(renderThinkingLines(thinkingBuf, cols) & @[""])
    thinkingBuf = ""

  proc flushTextAboveDock() =
    if inText:
      let rem = indentLines(mdStream.flushStreamMarkdown(), "  ")
      vp.activeTailLines.setLen(0)
      if rem.len > 0:
        vp.redrawDock(rem & @[""])
      else:
        vp.redrawDock()
      inText = false

  result = proc(ev: AgentEvent) =
    let (cols, rows) = terminalSize()
    mdStream.maxWidth = max(28, cols - 4)
    let maxErasable = rows - 1

    case ev.kind
    of aekRunStart:
      vp.setWorkingStatus("Thinking")

    of aekMessage:
      let current = vp.transcript.currentSegment()
      if ev.observedMessage.role == mrUser:
        if vp.transcript.segments[current].kind == segUser and vp.transcript.segments[current].entryId.len == 0:
          vp.transcript.segments[current].entryId = vp.rt.session.leafId
        vp.redrawDock()
      elif ev.observedMessage.role == mrToolResult and vp.transcript.segments[current].kind == segTool and
          vp.transcript.segments[current].entryId.len == 0:
        vp.transcript.segments[current].entryId = vp.rt.session.leafId

    of aekTurnStart:
      firstTurnSegment = vp.transcript.segments.len
      thinkingBuf = ""
      inText = false
      mdStream = newStreamMarkdownRenderer(max(28, cols - 4))
      vp.setWorkingStatus("Thinking")
      vp.redrawDock()

    of aekStream:
      let sev = ev.streamEvent
      case sev.kind
      of sekThinkingDelta:
        if not hideThinking:
          thinkingBuf.add(sev.thinkingDelta)
          let tailWrapped = renderThinkingLines(thinkingBuf, cols)
          if tailWrapped.len > maxErasable:
            vp.activeTailLines = tailWrapped[tailWrapped.len - maxErasable .. ^1]
          else:
            vp.activeTailLines = tailWrapped
          vp.redrawDock()

      of sekTextDelta:
        if thinkingBuf.len > 0:
          flushThinkingAboveDock()
        if not inText:
          discard vp.transcript.beginSegment(segAssistant, vp.rt.currentModel.id)
        inText = true
        vp.setWorkingStatus("Generating")
        let (committed, activeTail) = mdStream.stepStreamMarkdown(sev.textDelta, maxErasable)
        vp.activeTailLines = indentLines(activeTail, "  ")
        vp.redrawDock(indentLines(committed, "  "))

      of sekToolCallStart:
        if thinkingBuf.len > 0:
          flushThinkingAboveDock()
        if inText:
          flushTextAboveDock()
        vp.setWorkingStatus("Preparing tool", sev.callName)
        vp.redrawDock()

      of sekError:
        thinkingBuf = ""
        if inText:
          flushTextAboveDock()
        vp.activeTailLines.setLen(0)
        discard vp.transcript.beginSegment(segNotice)
        vp.redrawDock(@["  " & styleRed("✗ " & sev.errorMsg), ""])

      of sekRetryStart:
        if inText:
          flushTextAboveDock()
        vp.activeTailLines.setLen(0)
        vp.setWorkingStatus("Retrying", "attempt " & $sev.retryAttempt & " of " & $sev.retryLimit)
        vp.redrawDock(@["  " & styleYellow("⟳ Retry " & $sev.retryAttempt & "/" & $sev.retryLimit &
          " in " & formatFloat(sev.retryDelayMs.float / 1000.0, ffDecimal, 1) & "s")])

      else:
        discard

    of aekToolStart:
      if thinkingBuf.len > 0:
        flushThinkingAboveDock()
      if inText:
        flushTextAboveDock()
      let argSummary = summarizeToolArgs(ev.toolName, ev.toolArgs)
      let toolLine = "  " & styleCyan("● " & ev.toolName) & (if argSummary.len > 0: " " & styleDim(argSummary) else: "")
      vp.setWorkingStatus("Running " & ev.toolName, argSummary)
      discard vp.transcript.beginSegment(segTool, ev.toolName & (if argSummary.len > 0: " " & argSummary else: ""))
      vp.redrawDock(@[toolLine])

    of aekToolEnd:
      var commit: seq[string] = @[]
      if ev.toolOutput.isError:
        let errPreview = collectText(ev.toolOutput.content).splitLines()[0]
        commit.add("    " & styleRed("✗ " & errPreview))
      else:
        if ev.toolOutput.diff.len > 0:
          for dl in formatColoredDiffLines(ev.toolOutput.diff):
            commit.add("  " & dl)
        for line in subagentResultSummary(ev.endToolName, ev.toolOutput):
          commit.add(styleDim("    " & line))
        if ev.toolOutput.activatedTools.len > 0:
          commit.add("    " & styleGreen("+ Activated tools: ") & ev.toolOutput.activatedTools.join(", "))
      if commit.len > 0:
        vp.redrawDock(commit)

    of aekCompaction:
      if ev.summaryText.len == 0: return
      discard vp.transcript.beginSegment(segNotice)
      vp.redrawDock(@["  " & styleMagenta("⟳ Auto-compacted conversation (" & $ev.tokensBefore & " est. tokens summarized)")])

    of aekTurnEnd:
      if thinkingBuf.len > 0:
        flushThinkingAboveDock()
      if inText:
        flushTextAboveDock()

    of aekAssistantEnd:
      for i in firstTurnSegment ..< vp.transcript.segments.len:
        vp.transcript.segments[i].entryId = ev.assistantEntryId
      vp.redrawDock()

    of aekNotice:
      vp.printAboveDock("  " & styleYellow(ev.text))

    of aekRunEnd:
      vp.setWorkingStatus()
      vp.activeTailLines.setLen(0)
      if ev.finalMessage.stopReason in {srLength, srTurnLimit, srToolUse}:
        discard vp.transcript.beginSegment(segNotice)
        vp.redrawDock(@["  " & styleYellow(runStopMessage(ev.finalMessage, ev.totalTurns))])
      else:
        vp.redrawDock()
      vp.flushPaint(immediate = true)
    else: discard

# Interactive Searchable `/model` Selector (aligned with Pi's ModelSelectorComponent)

proc promptModelSelector*(rt: AgentRuntime, initialQuery = ""): ModelPickResult =
  ## Open an interactive searchable `/model` picker showing configured providers by default (with Ctrl+A all-models toggle & Ctrl+S save default).
  if not isInteractiveTerminal():
    return ModelPickResult(cancelled: true)

  var showAll = false
  var query = initialQuery.strip()
  var selectedIdx = 0
  var renderedLines = 0

  proc computeFiltered(): seq[tuple[model: ModelConfig, configured: bool, score: int]] =
    # When user types a search query that matches unconfigured built-ins (e.g. `6.2` or `openai`), include them automatically
    let pool = rt.providerRegistry.listSelectableModels(rt.cfg, rt.cliApiKey, includeUnconfigured = showAll or query.len > 0)
    for (m, isCfg) in pool:
      let searchTarget = m.provider & " " & m.provider & "/" & m.id & " " & m.id & " " & m.name
      let sc = if query.len == 0: 100 else: fuzzyScore(query, searchTarget)
      if sc > 0:
        let isCur = (m.provider == rt.currentModel.provider and m.id == rt.currentModel.id)
        let isDef = (m.provider == rt.cfg.settings.defaultProvider and m.id == rt.cfg.settings.defaultModel)
        let rankBonus = (if isCur and query.len == 0: 2000 elif isDef and query.len == 0: 1000 elif isCfg: 200 else: 0)
        result.add((m, isCfg, sc + rankBonus))
    result.sort(proc(a, b: tuple[model: ModelConfig, configured: bool, score: int]): int =
      let c = cmp(b.score, a.score)
      if c != 0: return c
      let p = cmp(a.model.provider, b.model.provider)
      if p != 0: return p
      cmp(a.model.id, b.model.id)
    )

  enterRawTerminalMode()
  defer:
    exitRawTerminalMode()

  var firstFrame = true
  while true:
    let (cols, _) = terminalSize()
    let items = computeFiltered()
    if firstFrame:
      firstFrame = false
      for idx, item in items.pairs:
        if item.model.provider == rt.currentModel.provider and item.model.id == rt.currentModel.id:
          selectedIdx = idx
          break
    if items.len == 0:
      selectedIdx = 0
    else:
      selectedIdx = clamp(selectedIdx, 0, items.high)

    var frame: seq[string] = @[]
    let rule = styleDim("─".repeat(cols))
    frame.add(rule)
    let scopeNote = if showAll:
      styleCyan("Showing all built-in & configured models") & styleDim(" (Ctrl+A configured only)")
    else:
      styleYellow("Only showing models from configured providers.") & styleDim(" Use /login or Ctrl+A for all.")
    frame.add("  " & truncateVisible(scopeNote, max(20, cols - 4)))

    let cursorBlk = if colorsActive(): "\x1b[7m \x1b[27m" else: "▏"
    let filterDisp = if query.len > 0: query & cursorBlk else: cursorBlk & styleDim(" Filter by provider or model name…")
    frame.add("  " & styleBold(styleCyan("🔍 ")) & truncateVisible(filterDisp, max(16, cols - 6)))
    frame.add("")

    if items.len == 0:
      frame.add("    " & styleDim("No matching models. Press Backspace or Ctrl+A to show unconfigured providers."))
    else:
      let maxShown = min(10, items.len)
      var startIdx = 0
      if selectedIdx >= maxShown:
        startIdx = selectedIdx - maxShown + 1
      for idx in startIdx ..< min(items.len, startIdx + maxShown):
        let (m, isCfg, _) = items[idx]
        let isSel = (idx == selectedIdx)
        let isCur = (m.provider == rt.currentModel.provider and m.id == rt.currentModel.id)
        let isDef = (m.provider == rt.cfg.settings.defaultProvider and m.id == rt.cfg.settings.defaultModel)
        let ptrStr = if isSel: styleCyan("  ❯ ") else: "    "
        let fullId = m.provider & "/" & m.id
        let distinctName = if m.name.toLowerAscii() != m.id.toLowerAscii(): " · " & m.name else: ""
        var badges = ""
        if isCur: badges.add(styleGreen(" [current]"))
        if isDef: badges.add(styleMagenta(" [default]"))
        if not isCfg: badges.add(styleYellow(" [no key]"))

        var caps: seq[string] = @[formatCompactCount(m.contextWindow) & " ctx"]
        if "image" in m.inputs: caps.add("vision")
        if m.reasoning: caps.add("thinking")
        let metaRight = styleDim(" (" & caps.join(", ") & ")")

        let primary = (if isSel: styleBold(styleCyan(fullId)) else: fullId) &
                      (if distinctName.len > 0: styleDim(distinctName) else: "") & badges & metaRight
        frame.add(ptrStr & truncateVisible(primary, max(20, cols - 6)))

      if items.len > maxShown:
        frame.add(styleDim("    (" & $(selectedIdx + 1) & "/" & $items.len & ")"))

    frame.add("")
    frame.add(styleDim(truncateVisible("  Enter select · Ctrl+S set as default · Ctrl+A toggle all · Esc cancel", cols)))
    frame.add(rule)

    beginSyncOutput()
    clearRenderedLines(renderedLines)
    for l in frame:
      stdout.write(l & "\n")
    renderedLines = frame.len
    endSyncOutput()

    let ev = readRawKey()
    case ev.kind
    of kkUp, kkCtrlP, kkShiftTab:
      if items.len > 0:
        selectedIdx = if selectedIdx == 0: items.high else: selectedIdx - 1
    of kkDown, kkTab, kkCtrlN:
      if items.len > 0:
        selectedIdx = (selectedIdx + 1) mod items.len
    of kkCtrlA:
      showAll = not showAll
      selectedIdx = 0
    of kkBackspace:
      if query.len > 0:
        let cut = prevUtf8Index(query, query.len)
        query = query[0 ..< cut]
        selectedIdx = 0
    of kkCtrlU, kkCtrlW:
      query = ""
      selectedIdx = 0
    of kkEnter, kkNewline, kkAltEnter:
      clearRenderedLines(renderedLines)
      if items.len > 0:
        return ModelPickResult(cancelled: false, chosenModel: items[selectedIdx].model, saveAsDefault: false)
      elif query.strip().len > 0:
        let (adhoc, _) = rt.providerRegistry.resolveModel(rt.cfg, query.strip(), cliApiKey = rt.cliApiKey)
        return ModelPickResult(cancelled: false, chosenModel: adhoc, saveAsDefault: false)
      return ModelPickResult(cancelled: true)
    of kkCtrlS:
      clearRenderedLines(renderedLines)
      if items.len > 0:
        return ModelPickResult(cancelled: false, chosenModel: items[selectedIdx].model, saveAsDefault: true)
      return ModelPickResult(cancelled: true)
    of kkEscape, kkCtrlC, kkCtrlD, kkEof:
      clearRenderedLines(renderedLines)
      return ModelPickResult(cancelled: true)
    of kkSpace, kkChar:
      let s = if ev.text.len > 0: ev.text elif ev.ch != '\0': $ev.ch else: ""
      if s.len > 0:
        query.add(s)
        selectedIdx = 0
    else:
      discard

# Interactive trust & runtime security prompts (suspend dock cleanly while prompting)

proc interactiveProjectTrustPrompt*(projectPath: string): Option[tuple[trusted: bool, persist: bool]] =
  if not isInteractiveTerminal():
    return none(tuple[trusted: bool, persist: bool])
  let ans = promptQuestionWidget(AskQuestionItem(
    id: "project_trust",
    header: "Security",
    question: "Trust project configuration (.pi / .agents/skills) in " & projectPath & "?",
    options: @[
      QuestionOption(label: "Trust and remember", description: "Save trust decision in ~/.pi/agent/trust.json"),
      QuestionOption(label: "Trust for this session only", description: "Load project resources once without saving"),
      QuestionOption(label: "Do not trust (Recommended for unknown repos)", description: "Skip project settings, MCP servers, prompts, and skills")
    ],
    multiSelect: false,
    allowOther: false
  ))
  if ans.cancelled or ans.selected.len == 0:
    return some((trusted: false, persist: false))
  case ans.selected[0]
  of "Trust and remember":
    some((trusted: true, persist: true))
  of "Trust for this session only":
    some((trusted: true, persist: false))
  else:
    some((trusted: false, persist: false))

proc interactiveSecurityPrompt*(action: PermissionAction, target: string, reason: string): PermissionDecision =
  if not isInteractiveTerminal():
    return pdDeny
  let shortTarget = if target.len > 100: target[0 ..< 97] & "..." else: target
  let ans = promptQuestionWidget(AskQuestionItem(
    id: "sec_prompt",
    header: "Security Guard",
    question: reason & "\n  Target: " & shortTarget,
    options: @[
      QuestionOption(label: "Allow once", description: "Permit this operation"),
      QuestionOption(label: "Deny", description: "Block this operation and inform the agent")
    ],
    multiSelect: false,
    allowOther: false
  ))
  if not ans.cancelled and ans.selected.len > 0 and ans.selected[0] == "Allow once":
    pdAllow
  else:
    pdDeny

# Print (-p) and JSONL (--mode json) non-interactive runners

proc runPrintMode*(rt: AgentRuntime, prompt: string, explicitFiles: seq[string]): int =
  ## Run one prompt to completion, printing the final assistant text (Markdown-rendered when TTY, raw when piped).
  let finalMsg = rt.runPrompt(prompt, explicitFiles)
  let exitCode = runExitCode(finalMsg.stopReason)
  let txt = if finalMsg.stopReason == srError: "" else: collectText(finalMsg.assistantBlocks)
  if txt.len > 0:
    if colorsActive() and isStdoutTty():
      let (cols, _) = terminalSize()
      stdout.writeLine(renderMarkdownText(txt, max(40, cols - 2)))
    else:
      stdout.writeLine(txt)
  if exitCode != 0:
    stderr.writeLine("Error: " & runStopMessage(finalMsg, rt.maxTurnsPerRun))
  exitCode

proc writeAgentJson(record: JsonNode) =
  stdout.writeLine(encodeJsonUtf8(record))
  stdout.flushFile()

proc makeJsonEventPrinter*(): AgentEventCallback =
  ## Emit Pi's message and tool lifecycle while retaining Ni's legacy delta records.
  var nextIndex = 0
  var textIndex = -1
  var thinkingIndex = -1
  var toolIndexes = initTable[int, int]()
  var usage = Usage()

  let emit = writeAgentJson

  proc update(event: JsonNode) =
    emit(%*{"type": "message_update", "usage": usage.toJson(), "assistantMessageEvent": event})

  return proc(ev: AgentEvent) =
    case ev.kind
    of aekRunStart:
      emit(%*{"type": "agent_start"})
    of aekTurnStart:
      nextIndex = 0
      textIndex = -1
      thinkingIndex = -1
      toolIndexes.clear()
      usage = Usage()
      emit(%*{"type": "turn_start", "turn": ev.turnIndex, "model": ev.modelId})
      emit(%*{"type": "message_start", "message": {"role": "assistant", "content": [],
        "model": ev.modelId, "stopReason": "pending", "timestamp": nowUnixMs()}})
    of aekMessage:
      let message = ev.observedMessage.toJson()
      emit(%*{"type": "message_start", "message": message})
      emit(%*{"type": "message_end", "message": message})
    of aekAssistantEnd:
      let message = ev.assistantMessage
      let text = collectText(message.assistantBlocks)
      let thinking = collectThinking(message.assistantBlocks)
      if textIndex >= 0: update(%*{"type": "text_end", "contentIndex": textIndex, "content": text})
      if thinkingIndex >= 0: update(%*{"type": "thinking_end", "contentIndex": thinkingIndex, "content": thinking})
      emit(%*{"type": "message_end", "message": message.toJson()})
    of aekStream:
      let sev = ev.streamEvent
      case sev.kind
      of sekTextDelta:
        if textIndex < 0:
          textIndex = nextIndex
          inc nextIndex
          update(%*{"type": "text_start", "contentIndex": textIndex})
        update(%*{"type": "text_delta", "contentIndex": textIndex, "delta": sev.textDelta})
        emit(%*{"type": "text_delta", "delta": sev.textDelta})
      of sekThinkingDelta:
        if thinkingIndex < 0:
          thinkingIndex = nextIndex
          inc nextIndex
          update(%*{"type": "thinking_start", "contentIndex": thinkingIndex})
        update(%*{"type": "thinking_delta", "contentIndex": thinkingIndex, "delta": sev.thinkingDelta})
        emit(%*{"type": "thinking_delta", "delta": sev.thinkingDelta})
      of sekToolCallStart:
        toolIndexes[sev.callIndex] = nextIndex
        update(%*{"type": "toolcall_start", "contentIndex": nextIndex, "id": sev.callId, "toolName": sev.callName})
        inc nextIndex
      of sekToolCallDelta:
        if toolIndexes.hasKey(sev.deltaIndex):
          update(%*{"type": "toolcall_delta", "contentIndex": toolIndexes[sev.deltaIndex], "delta": sev.argumentsDelta})
      of sekToolCallEnd:
        if toolIndexes.hasKey(sev.endIndex):
          update(%*{"type": "toolcall_end", "contentIndex": toolIndexes[sev.endIndex], "toolCall": sev.finishedCall.toJson()})
      of sekDone:
        usage = sev.usage
      of sekError:
        emit(%*{"type": "error", "message": sev.errorMsg})
      of sekRetryStart:
        emit(%*{"type": "auto_retry_start", "attempt": sev.retryAttempt, "maxAttempts": sev.retryLimit,
          "delayMs": sev.retryDelayMs, "errorMessage": sev.retryError})
      of sekRetryEnd:
        let event = %*{"type": "auto_retry_end", "success": sev.retryError.len == 0, "attempt": sev.retryAttempt}
        if sev.retryError.len > 0: event["finalError"] = %sev.retryError
        emit(event)
      of sekStart:
        discard
    of aekToolStart:
      emit(%*{"type": "tool_execution_start", "toolCallId": ev.toolCallId,
        "toolName": ev.toolName, "args": ev.toolArgs})
    of aekToolUpdate:
      emit(%*{"type": "tool_execution_update", "toolCallId": ev.updateToolCallId, "toolName": ev.updateToolName,
        "args": ev.updateToolArgs, "partialResult": {"content": [textBlock(ev.partialOutput).toJson()]}})
    of aekToolEnd:
      var content = newJArray()
      for blockItem in ev.toolOutput.content: content.add(blockItem.toJson())
      emit(%*{"type": "tool_execution_end", "toolCallId": ev.endToolCallId, "toolName": ev.endToolName,
        "isError": ev.toolOutput.isError, "output": collectText(ev.toolOutput.content), "durationMs": ev.toolDurationMs,
        "result": {"content": content}})
    of aekCompactionStart:
      emit(%*{"type": "compaction_start", "reason": ev.compactionReason})
    of aekCompaction:
      let event = %*{"type": "compaction_end", "reason": ev.compactionReason,
        "aborted": ev.compactionAborted, "willRetry": ev.summaryText.len > 0 and ev.compactionReason == "overflow"}
      if ev.summaryText.len > 0:
        event["result"] = %*{"summary": ev.summaryText, "firstKeptEntryId": ev.firstKeptId, "tokensBefore": ev.tokensBefore,
          "estimatedTokensAfter": ev.estimatedTokensAfter, "usage": ev.compactionUsage.toJson()}
      if ev.compactionError.len > 0: event["errorMessage"] = %ev.compactionError
      emit(event)
    of aekTurnEnd:
      var results = newJArray()
      for message in ev.turnToolResults: results.add(message.toJson())
      emit(%*{"type": "turn_end", "message": ev.assistantMessage.toJson(), "toolResults": results})
    of aekQueueUpdate:
      emit(%*{"type": "queue_update", "steering": ev.queuedSteering, "followUp": ev.queuedFollowUps})
    of aekNotice:
      emit(%*{"type": "notice", "text": ev.text})
    of aekRunEnd:
      var messages = newJArray()
      for message in ev.runMessages: messages.add(message.toJson())
      let reason = ev.finalMessage.stopReason
      let ended = %*{"type": "agent_end", "messages": messages, "willRetry": false,
        "turns": ev.totalTurns, "stopReason": $reason, "exitCode": runExitCode(reason)}
      if reason != srStop:
        ended["errorMessage"] = %runStopMessage(ev.finalMessage, ev.totalTurns)
      emit(ended)
      emit(%*{"type": "agent_settled", "aborted": ev.finalMessage.stopReason == srAborted})

proc runJsonMode*(rt: AgentRuntime, prompt: string, explicitFiles: seq[string]): int =
  ## Run one prompt to completion, emitting structured JSONL agent events on stdout.
  writeAgentJson(rt.session.sessionHeaderToJson())
  let finalMsg = rt.runPrompt(prompt, explicitFiles, onEvent = makeJsonEventPrinter())
  runExitCode(finalMsg.stopReason)

# Slash command handlers

proc helpMarkdown(): string =
  """
### Slash Commands

| Command | Description |
| :--- | :--- |
| `/model [query]` | Interactive model selector (configured providers, `Ctrl+S` save default) |
| `/thinking [level]` | Set reasoning effort (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`) |
| `/copy [last\|code\|diff\|<N>]` | Copy last reply, fenced code block, or edit diff to clipboard |
| `/diff` | Show the staged, unstaged, and untracked changes in this Git workspace |
| `/search [query]` | Find text in the current conversation, including older saved messages |
| `/new` · `/resume` · `/clear` | Start new session, resume saved session, or reset root branch |
| `/tree` · `/rewind` · `/agents` · `/fork` · `/export` | Switch conversation branch, rewind files, manage subagents, fork session, or export HTML/MD/JSONL |
| `/compact` · `/session` · `/name` | Compact context history, inspect token/cost stats, or rename session |
| `/skills` · `/prompts` · `/mcp` | List Agent Skills, Markdown prompt templates, or MCP servers |
| `/tools` · `/trust` · `/reload` | Toggle tools, manage project trust, or reload `~/.pi/agent` config |
| `/login` · `/logout` · `/hotkeys` | Manage provider credentials in `auth.json` or view editor shortcuts |
| `!<cmd>` · `!!<cmd>` | Enter Bash mode. `!` adds the result to context. `!!` keeps it local. |
"""

proc hotkeysMarkdown(): string =
  """
### Editor Shortcuts

| Keys | Action |
| :--- | :--- |
| `Enter` | Submit prompt or queue a steering message during a reply |
| `!` at the start | Open Bash mode. `Enter` runs the command or queues it until the reply finishes. |
| `Alt+Enter` (`Ctrl+Q` on Windows) | Default shortcut to queue a follow-up after the current reply |
| `Ctrl+J` / `Shift+Enter` | Insert newline (or end line with `\`) |
| `Ctrl+R` | Search input history. Repeat to go older, Enter to recall, or Esc to cancel. |
| `Tab` / `Shift+Tab` | Trigger or accept `/command`, `/model`, and `@file` autocomplete |
| `↑` / `↓` · `Ctrl+P` / `Ctrl+N` | Navigate lines, autocomplete popup, or persistent history |
| `Alt+B` / `Alt+F` · `Ctrl+A` / `Ctrl+E` | Jump by word or start/end of line |
| `Ctrl+U` / `Ctrl+K` / `Ctrl+W` / `Ctrl+Y` | Kill line/word into kill-ring & yank |
| `Ctrl+_` / `Ctrl+Z` · `Ctrl+G` | Undo edit or open `$VISUAL` / `$EDITOR` |
| `PgUp` / `PgDn` · wheel | Scroll transcript history (input box stays pinned at the bottom) |
| `Shift+↑` / `Shift+↓` · `Home` / `End` | Scroll one line, jump to the oldest row, or back to the live tail |
| `Esc` / `Ctrl+C` · `Ctrl+D` | Interrupt active turn, clear input, or exit on empty prompt |
"""

proc handleCopyCommand*(rt: AgentRuntime, argStr: string, vp: DockViewport = nil) =
  proc say(s: string) =
    if not vp.isNil: vp.printAboveDock(s) else: stdout.writeLine(s)

  let sub = argStr.strip().toLowerAscii()
  if sub == "diff":
    if rt.lastDiff.len == 0:
      say("  " & styleYellow("No edit diff available to copy yet."))
      return
    let (ok, meth) = copyToClipboard(rt.lastDiff)
    if ok:
      say("  " & styleGreen("✓ Copied last diff (" & $rt.lastDiff.len & " chars via " & meth & ")"))
    else:
      say("  " & styleRed("Clipboard unavailable."))
    return

  if rt.lastAssistantText.len == 0:
    say("  " & styleYellow("No assistant reply available to copy yet."))
    return

  if sub == "code" or (sub.len > 0 and sub.allCharsInSet({'0'..'9'})):
    let blocks = extractCodeBlocks(rt.lastAssistantText)
    if blocks.len == 0:
      say("  " & styleYellow("No fenced code blocks found in the last assistant reply."))
      return
    var targetIdx = blocks.high
    if sub != "code":
      let parsedIdx = (try: parseInt(sub) except ValueError: 1) - 1
      if parsedIdx < 0 or parsedIdx >= blocks.len:
        say("  " & styleYellow("Code block index out of range (1.." & $blocks.len & ")."))
        return
      targetIdx = parsedIdx
    elif blocks.len > 1 and isInteractiveTerminal():
      if not vp.isNil: vp.suspendDock()
      var opts: seq[QuestionOption] = @[]
      for i, cb in blocks.pairs:
        let preview = cb.strip().splitLines()[0]
        opts.add(QuestionOption(
          label: "Block #" & $(i + 1) & " (" & $cb.splitLines().len & " lines)",
          description: (if preview.len > 60: preview[0 ..< 57] & "..." else: preview)
        ))
      let pick = promptQuestionWidget(AskQuestionItem(
        id: "copy_code",
        header: "Clipboard",
        question: "Which code block do you want to copy?",
        options: opts,
        multiSelect: false,
        allowOther: false
      ))
      if not vp.isNil: vp.resumeDock()
      if pick.cancelled or pick.selected.len == 0:
        return
      for i, opt in opts.pairs:
        if opt.label == pick.selected[0]:
          targetIdx = i
          break

    let (ok, meth) = copyToClipboard(blocks[targetIdx])
    if ok:
      say("  " & styleGreen("✓ Copied code block #" & $(targetIdx + 1) & " (" & $blocks[targetIdx].len & " chars via " & meth & ")"))
    else:
      say("  " & styleRed("Clipboard unavailable."))
    return

  let (ok, meth) = copyToClipboard(rt.lastAssistantText)
  if ok:
    say("  " & styleGreen("✓ Copied last assistant message (" & $rt.lastAssistantText.len & " chars via " & meth & ")"))
  else:
    say("  " & styleRed("Clipboard unavailable."))

proc applyChosenModel(rt: AgentRuntime, m: ModelConfig, thinkOpt = none(ThinkingLevel), saveDefault = false, vp: DockViewport = nil) =
  rt.switchModel(m)
  let targetThink = if thinkOpt.isSome:
    clampThinkingLevel(m, thinkOpt.get)
  else:
    clampThinkingLevel(m, rt.thinkingLevel)
  if targetThink != rt.thinkingLevel:
    rt.switchThinkingLevel(targetThink)

  var savedNote = ""
  if saveDefault:
    if saveDefaultModelInSettings(rt.cfg.agentDir, m.provider, m.id):
      rt.cfg.settings.defaultProvider = m.provider
      rt.cfg.settings.defaultModel = m.id
      savedNote = " [saved as default]"

  let msg = "  " & styleGreen("✓ Model: ") & styleBold(m.provider & "/" & m.id) &
            styleDim(" (" & m.name & ", thinking=" & $rt.thinkingLevel & ")") & styleMagenta(savedNote)
  if not vp.isNil:
    vp.ed.modelItems = buildModelAutocompleteItems(rt)
    vp.printAboveDock(msg)
  else:
    stdout.writeLine(msg)

proc handleModelSlash(rt: AgentRuntime, arg: string, vp: DockViewport) =
  let pat = arg.strip()
  if pat.len > 0:
    let (m, thinkOpt) = rt.providerRegistry.resolveModel(rt.cfg, pat, cliApiKey = rt.cliApiKey)
    applyChosenModel(rt, m, thinkOpt, saveDefault = false, vp = vp)
    return

  vp.suspendDock()
  let pick = promptModelSelector(rt)
  vp.resumeDock()
  if not pick.cancelled:
    applyChosenModel(rt, pick.chosenModel, saveDefault = pick.saveAsDefault, vp = vp)

proc reloadRuntimeResources(rt: AgentRuntime, vp: DockViewport) =
  let newCfg = loadRuntimeConfig(rt.cfg.cwd, rt.cfg.agentDir, rt.cfg.projectTrusted, rt.configOverrides)
  rt.cfg = newCfg
  rt.security.mode = newCfg.settings.securityMode
  rt.providerRegistry = newProviderRegistry(newCfg, rt.providerRegistry.transport)
  if not rt.mcpManager.isNil:
    rt.mcpManager.closeAll()
  let discoveredProfiles = discoverSubagentProfiles(newCfg.agentDir, newCfg.cwd, newCfg.projectTrusted)
  rt.subagentProfiles = discoveredProfiles.profiles
  rt.subagentProfileDiagnostics = discoveredProfiles.diagnostics
  let extraTools = if rt.subagentsEnabled: subagentTools(rt.subagentProfiles) else: @[]
  let (newToolReg, newMcp) = configureRuntimeTools(newCfg, rt.toolOverrides, rt.noTools, rt.noMcp, rt.security, extraTools)
  let (newSkills, newTpls, resourceDiags) = discoverRuntimeResources(newCfg, rt.configOverrides)
  rt.toolRegistry = newToolReg
  rt.mcpManager = newMcp
  rt.skills = newSkills
  rt.promptTemplates = newTpls
  vp.ed.commands = buildSlashCommandDefs(rt)
  vp.ed.modelItems = buildModelAutocompleteItems(rt)
  vp.followUpKeys = loadFollowUpKeys(newCfg.agentDir)
  vp.ed.invalidateFileCache()
  var lines = @["  " & styleGreen("✓ Reloaded config: ") &
                $newSkills.len & " skill(s), " & $newTpls.len & " prompt template(s), " &
                $newMcp.servers.len & " MCP server(s)."]
  for d in newCfg.diagnostics & resourceDiags & newMcp.diagnostics & discoveredProfiles.diagnostics:
    lines.add("    " & styleYellow("! " & d))
  vp.printAboveDock(lines)

proc runAgentTurnDocked(vp: DockViewport, prompt: string, explicitFiles: openArray[string] = []) =
  ## Run an agent prompt while keeping the bottom input bar docked, animating status, and accepting live Esc / queued follow-ups.
  let rt = vp.rt
  let runAbort = newAbortFlag()
  activeRunAbort = runAbort
  vp.workingStarted = getMonoTime()

  # Wrap ask_question & security prompt so modal selectors cleanly suspend/resume the docked bar
  let origAsk = rt.askQuestion
  let origSecPrompt = rt.security.prompt
  if isInteractiveTerminal():
    rt.askQuestion = proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
      vp.suspendDock()
      exitRawTerminalMode()
      defer:
        enterRawTerminalMode()
        vp.resumeDock()
      if origAsk.isNil: promptAskQuestionsInteractive(questions) else: origAsk(questions)
    rt.security.prompt = proc(action: PermissionAction, target, reason: string): PermissionDecision =
      vp.suspendDock()
      exitRawTerminalMode()
      defer:
        enterRawTerminalMode()
        vp.resumeDock()
      if origSecPrompt.isNil: interactiveSecurityPrompt(action, target, reason)
      else: origSecPrompt(action, target, reason)

  rt.providerRegistry.onIdleTick = proc() =
    # Poll non-blocking user keys while waiting on LLM SSE stream
    while true:
      let kevOpt = vp.pollDockKey(0)
      if kevOpt.isNone:
        break
      let kev = kevOpt.get
      if kev.kind == kkEof:
        runAbort.aborted = true
        break
      if not vp.ed.searchingHistory() and ((kev.kind == kkEscape and vp.ed.acKind == ackNone) or
          (kev.kind == kkCtrlC and vp.ed.currentText().len == 0)):
        runAbort.aborted = true
        vp.setWorkingStatus("Interrupting")
      else:
        let followUp = kev.kind in vp.followUpKeys
        let inputKey = if followUp: KeyEvent(kind: kkEnter) else: kev
        let outOpt = vp.handleDockKey(inputKey)
        if outOpt.isSome and outOpt.get.kind == eokSubmit and outOpt.get.text.strip().len > 0:
          if shellPrefixLen(outOpt.get.text) > 0:
            vp.queuedShellCommands.add(outOpt.get.text)
          elif followUp:
            rt.followUpQueue.add(QueuedPrompt(text: outOpt.get.text))
          else:
            rt.steeringQueue.add(QueuedPrompt(text: outOpt.get.text))
      vp.redrawDock()

    vp.refreshWorkingPaint()

  defer:
    rt.providerRegistry.onIdleTick = nil
    rt.askQuestion = origAsk
    rt.security.prompt = origSecPrompt
    activeRunAbort = nil
    vp.setWorkingStatus()
    vp.activeTailLines.setLen(0)

  discard rt.runPrompt(
    prompt,
    explicitFiles,
    onEvent = makeInteractiveEventPrinter(rt.cfg.settings.hideThinkingBlock, vp),
    abort = runAbort
  )
  vp.ed.invalidateFileCache()

proc pollKeysDuringCommand(vp: DockViewport, abort: AbortFlag, deferredText: var string) =
  ## Keep the editor and Esc alive while a slow slash command is on the main
  ## thread. A submitted prompt is held aside and run after the command.
  while true:
    let kevOpt = vp.pollDockKey(0)
    if kevOpt.isNone:
      break
    let kev = kevOpt.get
    if kev.kind == kkEof:
      abort.aborted = true
      break
    if (kev.kind == kkEscape and vp.ed.acKind == ackNone) or
        (kev.kind == kkCtrlC and vp.ed.currentText().len == 0):
      abort.aborted = true
    else:
      let outcome = vp.handleDockKey(kev)
      if outcome.isSome and outcome.get.kind == eokSubmit and
          outcome.get.text.strip().len > 0:
        deferredText = outcome.get.text
    vp.redrawDock()

proc runInteractiveRepl*(rt: AgentRuntime, initialPrompt = "", initialFiles: seq[string] = @[],
                         noAltScreen = false): int =
  ## Run the interactive editor in a fixed viewport or the terminal's regular scrollback.
  installCtrlCHandler()
  let reporter = newHerdrReporter()
  let ask = rt.askQuestion
  let permission = rt.security.prompt
  if not reporter.isNil:
    if not ask.isNil:
      rt.askQuestion = proc(questions: seq[AskQuestionItem]): seq[AskQuestionAnswer] =
        let previous = reporter.state
        reporter.report(hsBlocked)
        defer: reporter.report(previous)
        ask(questions)
    if not permission.isNil:
      rt.security.prompt = proc(action: PermissionAction, target, reason: string): PermissionDecision =
        let previous = reporter.state
        reporter.report(hsBlocked)
        defer: reporter.report(previous)
        permission(action, target, reason)
  defer:
    rt.askQuestion = ask
    rt.security.prompt = permission
    reporter.close()

  let keyReady = rt.providerRegistry.resolveProviderApiKey(rt.cfg, rt.currentModel.provider, rt.cliApiKey).isSome

  var banner: seq[string] = @[]
  banner.add(styleBold(styleCyan(NiEmoji & " ni v" & NiVersion)) & styleDim(" — Fast Nim coding agent (Pi config compatible)"))
  banner.add(
    styleDim("  Model     : ") & styleCyan(rt.currentModel.provider & "/" & rt.currentModel.id) &
                   styleDim(" (" & rt.currentModel.name & ")") &
                   (if keyReady: styleGreen(" ✓") else: styleYellow(" (no key — run /login " & rt.currentModel.provider & ")")))
  banner.add(
    styleDim("  Resources : ") &
                   $rt.toolRegistry.activeNames.len & " tools · " &
                   $rt.skills.len & " skills · " &
                   $rt.promptTemplates.len & " prompts · " &
                   $rt.mcpManager.servers.len & " MCP" &
                   (if rt.cfg.contextFiles.len > 0: " · " & $rt.cfg.contextFiles.len & " AGENTS.md" else: ""))
  banner.add(styleDim("  Shortcuts : /model switch · /help commands · Tab complete · Ctrl+J newline · Esc interrupt"))
  banner.add("")
  for d in rt.cfg.diagnostics & rt.mcpManager.diagnostics:
    banner.add("  " & styleYellow("! " & d))

  let ed = newInputEditor(
    workspaceRoot = rt.cfg.cwd,
    historyFile = rt.cfg.agentDir / "ni_history.jsonl",
    commands = buildSlashCommandDefs(rt),
    modelItems = buildModelAutocompleteItems(rt)
  )
  let vp = newDockViewport(rt, ed, noAltScreen)
  if vp.fullScreen:
    enterFullScreen()
    enterRawTerminalMode()
  defer:
    if vp.fullScreen:
      vp.suspendDock()
      exitFullScreen()
      exitRawTerminalMode()

  proc tryRunShell(input: string): bool =
    let trimmed = input.strip()
    let prefix = shellPrefixLen(trimmed)
    if prefix == 0: return false
    let command = trimmed[prefix .. ^1].strip()
    if command.len == 0:
      vp.redrawDock()
      return true

    reporter.report(hsWorking)
    let runAbort = newAbortFlag()
    activeRunAbort = runAbort
    defer:
      activeRunAbort = nil
      vp.setWorkingStatus()
      vp.activeTailLines.setLen(0)
      vp.redrawDock()
      reporter.report(hsIdle)
    if vp.fullScreen:
      runAbort.onIdle = proc() =
        let key = vp.pollDockKey(0)
        if key.isSome:
          if key.get.kind in {kkEscape, kkCtrlC, kkEof}: runAbort.aborted = true
          elif key.get.kind notin {kkEnter, kkAltEnter}:
            discard vp.handleDockKey(key.get)
            vp.redrawDock()
        vp.refreshWorkingPaint()

    let commandLines = stripAnsi(command).split('\n')
    var header = @["  " & styleYellow("$ " & commandLines[0])]
    for i in 1 ..< commandLines.len:
      header.add("    " & commandLines[i])
    vp.workingStarted = getMonoTime()
    vp.setWorkingStatus("Running shell", commandLines[0])
    let shellSegment = if vp.fullScreen: vp.transcript.beginSegment(segNotice, "$ " & commandLines[0])
      else: -1
    vp.redrawDock(header)

    var pendingLine = ""
    proc shellOutputLine(line: string): string =
      let content = line.strip(leading = false, chars = {'\r'})
      "  " & (if vp.fullScreen: content else: fitScreenRow(stripAnsi(content), high(int)))

    proc streamShellOutput(chunk: string) =
      let parts = chunk.split('\n')
      pendingLine.add(parts[0])
      var committed: seq[string]
      if parts.len > 1:
        committed.add(shellOutputLine(pendingLine))
        for line in parts[1 ..< parts.high]:
          committed.add(shellOutputLine(line))
        pendingLine = parts[^1]
      if vp.fullScreen:
        vp.activeTailLines.setLen(0)
        if pendingLine.len > 0:
          let preview = utf8BoundaryBefore(pendingLine, min(pendingLine.len, 4096))
          vp.activeTailLines.add(shellOutputLine(pendingLine[0 ..< preview]))
      vp.redrawDock(committed)

    let res = try:
      runInteractiveUserShell(command, rt.cfg.cwd, rt.cfg.settings, rt.security, runAbort,
        onOutput = streamShellOutput)
    except CatchableError as e:
      vp.printAboveDock("  " & styleRed(e.msg))
      return true

    vp.activeTailLines.setLen(0)
    var lines: seq[string]
    if pendingLine.len > 0:
      lines.add(shellOutputLine(pendingLine))
    if res.aborted:
      lines.add("  " & styleYellow("[cancelled]"))
    elif res.exitCode != 0:
      lines.add("  " & styleYellow("[exit code " & $res.exitCode & "]"))
    lines.add("")
    if prefix == 1:
      let trunc = truncateHead(res.output.replace("\r\n", "\n"))
      let entryId = rt.session.appendMessage(newUserMessage(
        "<user_shell command=\"" & command & "\" exit_code=\"" & $res.exitCode & "\">\n" & trunc.content & "\n</user_shell>"
      ))
      if shellSegment >= 0: vp.transcript.segments[shellSegment].entryId = entryId
    vp.redrawDock(lines)
    ed.invalidateFileCache()
    true

  proc runTurn(prompt: string, explicitFiles: seq[string] = @[]) =
    reporter.report(hsWorking)
    defer: reporter.report(hsIdle)
    let usageBefore = rt.session.totalUsage
    let startedAt = getMonoTime()
    if vp.fullScreen:
      runAgentTurnDocked(vp, prompt, explicitFiles)
      while vp.queuedShellCommands.len > 0:
        let command = vp.queuedShellCommands[0]
        vp.queuedShellCommands.delete(0)
        discard tryRunShell(command)
    else:
      let runAbort = newAbortFlag()
      activeRunAbort = runAbort
      defer: activeRunAbort = nil
      discard rt.runPrompt(prompt, explicitFiles,
        onEvent = makeInteractiveEventPrinter(rt.cfg.settings.hideThinkingBlock), abort = runAbort)
    let receipt = formatUsageReceipt(usageDelta(rt.session.totalUsage, usageBefore),
      (getMonoTime() - startedAt).inMilliseconds)
    if receipt.len > 0:
      vp.printAboveDock(styleDim(receipt))

  proc runDeferredInput(text: string, cols: int) =
    ## Input submitted while a slow command owned the main thread. Slash and
    ## shell commands go back to the editor so their dispatch rules still run.
    if text.startsWith("/") or text.startsWith("!"):
      vp.ed.setText(text)
      vp.printAboveDock("  " & styleDim("Input restored; press Enter to run it."))
      vp.redrawDock()
    else:
      vp.beginUserTurn(text, cols)
      runTurn(text)

  vp.restoreTranscript(banner)
  if initialPrompt.strip().len > 0 or initialFiles.len > 0:
    let (cols, _) = terminalSize()
    if initialPrompt.strip().len > 0:
      vp.beginUserTurn(initialPrompt, cols)
    else:
      vp.redrawDock()
    runTurn(initialPrompt, initialFiles)
  else:
    reporter.report(hsIdle)

  proc suspendEditor() =
    vp.suspendDock()
    if vp.fullScreen: exitRawTerminalMode()

  proc resumeEditor() =
    if vp.fullScreen: enterRawTerminalMode()
    vp.resumeDock()

  proc readDockedInput(): EditorOutcome =
    while true:
      vp.flushPaint()
      let waitMs = if vp.isDockedActive() and vp.paintPending:
        max(1, (vp.nextPaint - getMonoTime()).inMilliseconds + 1).int else: 100
      let event = vp.pollDockKey(waitMs)
      if event.isNone:
        if terminalSize() != vp.drawnSize:
          vp.redrawDock()
        continue
      let ev = event.get
      if ev.kind == kkCtrlG and not ed.searchingHistory():
        suspendEditor()
        try: discard ed.handleKeyEvent(ev, allowExternalEditor = true)
        finally: resumeEditor()
        continue
      let outcome = vp.handleDockKey(ev)
      if outcome.isSome: return outcome.get
      sigintCount = 0
      vp.redrawDock()

  while true:
    let outcome = if vp.fullScreen: readDockedInput()
      else: ed.readPromptInteractive(buildEditorStatus(rt, vp.gitBranch))
    case outcome.kind
    of eokEof:
      vp.suspendDock()
      break
    of eokCancel:
      inc sigintCount
      if sigintCount >= 2:
        vp.suspendDock()
        break
      vp.printAboveDock(styleDim("  (Press Ctrl+C again or Ctrl+D to exit)"))
      continue
    of eokSubmit:
      sigintCount = 0

    let rawInput = outcome.text
    let trimmed = rawInput.strip()
    if trimmed.len == 0:
      vp.redrawDock()
      continue

    let (cols, _) = terminalSize()

    if tryRunShell(trimmed): continue

    # 2. Slash commands (except `/skill:<name>` and matching `/<prompt-template>`, which run as agent prompts)
    if trimmed.startsWith("/") and not trimmed.startsWith("/skill:"):
      if expandPromptTemplateCommand(trimmed, rt.promptTemplates).isSome:
        if vp.fullScreen: vp.beginUserTurn(outcome.displayText, cols)
        runTurn(rawInput)
        continue

      let spIdx = trimmed.find({' ', '\t', '\n'})
      let cmd = (if spIdx < 0: trimmed else: trimmed[0 ..< spIdx]).toLowerAscii()
      let arg = if spIdx < 0: "" else: trimmed[spIdx + 1 .. ^1].strip()

      case cmd
      of "/quit", "/exit", "/q":
        vp.suspendDock()
        break
      of "/help", "/?":
        vp.printAboveDock(indentLines(renderMarkdown(helpMarkdown(), max(36, cols - 4)), "  ") & @[""])
      of "/hotkeys", "/keys":
        vp.printAboveDock(indentLines(renderMarkdown(hotkeysMarkdown(), max(36, cols - 4)), "  ") & @[""])
      of "/copy":
        handleCopyCommand(rt, arg, vp)
      of "/diff":
        if arg.len > 0:
          vp.printAboveDock("  " & styleYellow("Usage: /diff"))
        elif vp.fullScreen:
          let diffAbort = newAbortFlag()
          var deferredDiff = ""
          vp.setWorkingStatus("Reading diff")
          vp.redrawDock()
          vp.flushPaint(immediate = true)
          handleWorkspaceDiff(vp, diffAbort, proc() =
            pollKeysDuringCommand(vp, diffAbort, deferredDiff)
            vp.refreshWorkingPaint())
          vp.setWorkingStatus()
          if diffAbort.aborted:
            vp.redrawDock()
          elif deferredDiff.strip().len > 0:
            runDeferredInput(deferredDiff, cols)
          else:
            vp.redrawDock()
        else:
          handleWorkspaceDiff(vp)
      of "/search":
        let items = conversationSearchItems(rt.session)
        if items.len == 0:
          vp.printAboveDock("  " & styleDim("No searchable conversation messages yet."))
          continue
        var query = stripAnsi(arg)
        if not supportsAnsiOutput():
          let terms = searchTerms(query)
          if terms.len == 0:
            vp.printAboveDock("  " & styleYellow("Use /search <text> to search in this terminal."))
            continue
          var hit = -1
          for i, item in items:
            let searchable = toLower(item.option.label & " " & item.option.description)
            if terms.allIt(it in searchable):
              hit = i
              break
          if hit >= 0: showConversationMatch(vp, items[hit], query)
          else: vp.printAboveDock("  " & styleDim("No matching conversation messages."))
          continue

        var picks: seq[QuestionOption]
        for item in items: picks.add(item.option)
        suspendEditor()
        var selected, row = -1
        try:
          selected = selectSearchableOption("Search conversation", picks, query, addr query)
          if selected >= 0 and vp.fullScreen:
            row = vp.transcript.visibleSearchLine(items[selected].entryId, searchTerms(query))
            if row >= 0: vp.transcript.revealLine(row)
        finally:
          resumeEditor()
        if selected >= 0 and row < 0:
          showConversationMatch(vp, items[selected], query)
      of "/model":
        if vp.fullScreen: exitRawTerminalMode()
        try: handleModelSlash(rt, arg, vp)
        finally:
          if vp.fullScreen: enterRawTerminalMode()
        vp.redrawDock()
      of "/thinking":
        let availLevels = supportedThinkingLevels(rt.currentModel)
        if arg.len > 0:
          let lv = clampThinkingLevel(rt.currentModel, parseThinkingLevel(arg, rt.thinkingLevel))
          rt.switchThinkingLevel(lv)
          vp.printAboveDock("  " & styleGreen("✓ Thinking level: ") & styleBold($lv))
        else:
          suspendEditor()
          var opts: seq[QuestionOption] = @[]
          for lv in availLevels:
            let curTag = if lv == rt.thinkingLevel: " [current]" else: ""
            opts.add(QuestionOption(label: $lv & curTag, description: "Set reasoning effort to " & $lv))
          let ans = promptQuestionWidget(AskQuestionItem(
            id: "thinking",
            header: "Thinking",
            question: "Choose reasoning effort level for " & rt.currentModel.id & ":",
            options: opts,
            multiSelect: false,
            allowOther: false
          ))
          resumeEditor()
          if not ans.cancelled and ans.selected.len > 0:
            let rawLv = ans.selected[0].split(' ')[0]
            let lv = parseThinkingLevel(rawLv)
            rt.switchThinkingLevel(lv)
            vp.printAboveDock("  " & styleGreen("✓ Thinking level: ") & styleBold($lv))
      of "/login":
        let prov = if arg.len > 0: arg else: rt.currentModel.provider
        suspendEditor()
        stdout.write("  " & styleCyan("Enter API key for '" & prov & "' (or !command / $ENV_VAR): "))
        stdout.flushFile()
        var k = ""
        if readTerminalLine(k) and k.strip().len > 0:
          saveApiKeyCredential(rt.cfg.agentDir, prov, k.strip())
          rt.cfg.auth = loadAuthFile(rt.cfg.agentDir / "auth.json", rt.cfg.diagnostics)
          ed.modelItems = buildModelAutocompleteItems(rt)
          stdout.writeLine("  " & styleGreen("✓ Saved credential for '" & prov & "' in " & (rt.cfg.agentDir / "auth.json")))
        resumeEditor()
      of "/logout":
        let prov = if arg.len > 0: arg else: rt.currentModel.provider
        if removeStoredCredential(rt.cfg.agentDir, prov):
          rt.cfg.auth.del(prov)
          ed.modelItems = buildModelAutocompleteItems(rt)
          vp.printAboveDock("  " & styleGreen("✓ Removed stored credential for '" & prov & "'"))
        else:
          vp.printAboveDock("  " & styleYellow("No stored credential in auth.json for '" & prov & "'"))
      of "/skills":
        if rt.skills.len == 0:
          vp.printAboveDock("  " & styleDim("No skills discovered (~/.pi/agent/skills, ~/.agents/skills, .pi/skills)."))
        else:
          var lines: seq[string] = @[]
          for sk in rt.skills:
            let modeTag = if sk.disableModelInvocation: " [manual /skill:" & sk.name & " only]" else: ""
            lines.add("  • " & styleBold(sk.name) & styleDim(" (" & sk.source & ")" & modeTag) & " — " & sk.description)
          lines.add("")
          vp.printAboveDock(lines)
      of "/prompts":
        if rt.promptTemplates.len == 0:
          vp.printAboveDock("  " & styleDim("No prompt templates discovered (~/.pi/agent/prompts, .pi/prompts)."))
        else:
          var lines: seq[string] = @[]
          for tpl in rt.promptTemplates:
            let hintStr = if tpl.argumentHint.len > 0: " " & tpl.argumentHint else: ""
            lines.add("  • " & styleBold("/" & tpl.name) & styleCyan(hintStr) & styleDim(" (" & tpl.source & ") — ") & tpl.description)
          lines.add("")
          vp.printAboveDock(lines)
      of "/mcp":
        let words = arg.splitWhitespace()
        let mcpAction = if words.len > 0: words[0].toLowerAscii() else: "list"
        if mcpAction == "reconnect":
          reloadRuntimeResources(rt, vp)
        elif mcpAction in ["login", "logout", "enable", "disable"]:
          if words.len < 2 or words.len > 3:
            vp.printAboveDock("  " & styleYellow("Usage: /mcp " & mcpAction & " <server> [tool]"))
            continue
          try:
            let server = findMcpConfig(rt.cfg, words[1])
            case mcpAction
            of "login":
              suspendEditor()
              try:
                signInMcp(rt.cfg, server, announce = proc(url: string) =
                  stdout.writeLine("Authorize in a browser: " & url)
                  stdout.flushFile())
              finally:
                resumeEditor()
            of "logout":
              signOutMcp(rt.cfg, server)
            else:
              let tool = if words.len == 3: words[2] else: ""
              setMcpEnabled(rt.cfg, server, mcpAction == "enable", tool)
            reloadRuntimeResources(rt, vp)
          except CatchableError as e:
            vp.printAboveDock("  " & styleRed(e.msg))
        elif rt.mcpManager.servers.len == 0:
          vp.printAboveDock("  " & styleDim("No MCP servers configured (~/.pi/agent/mcp.json or .pi/mcp.json)."))
        else:
          var lines: seq[string] = @[]
          for sname, sess in rt.mcpManager.servers.pairs:
            let stColor = case sess.state
              of mcsConnected: styleGreen($sess.state)
              of mcsFailed: styleRed($sess.state)
              else: styleDim($sess.state)
            lines.add("  • " & styleBold(sname) & " [" & stColor & ", " & $sess.config.transportKind &
                      ", exposure=" & $sess.config.exposure & ", tools=" & $sess.remoteTools.len & "]")
            if sess.lastError.len > 0:
              lines.add("    " & styleRed($sess.failureKind & ": " & sess.lastError))
          lines.add("")
          vp.printAboveDock(lines)
      of "/tools":
        if arg.len > 0 and not rt.noTools:
          let parts = arg.split({',', ' '})
          rt.toolOverrides.add(parts)
          rt.toolRegistry.applyToolOverrides(parts)
          vp.contextRevision.session = nil
        var lines: seq[string] = @[]
        for tname, t in rt.toolRegistry.tools.pairs:
          let mark = if tname in rt.toolRegistry.activeNames: styleGreen("●") else: styleDim("○")
          lines.add("  " & mark & " " & styleBold(tname) & styleDim(" (" & $t.exposure & ") — " & t.snippet))
        lines.add("")
        vp.printAboveDock(lines)
      of "/trust":
        case arg.toLowerAscii()
        of "allow", "true", "yes":
          saveProjectTrust(rt.cfg.agentDir, rt.cfg.cwd, some(true))
          rt.cfg.projectTrusted = true
          reloadRuntimeResources(rt, vp)
          vp.printAboveDock("  " & styleGreen("✓ Project trusted and saved to trust.json."))
        of "deny", "false", "no":
          saveProjectTrust(rt.cfg.agentDir, rt.cfg.cwd, some(false))
          rt.cfg.projectTrusted = false
          reloadRuntimeResources(rt, vp)
          vp.printAboveDock("  " & styleYellow("Project marked untrusted in trust.json."))
        else:
          vp.printAboveDock("  Project trusted: " & (if rt.cfg.projectTrusted: styleGreen("yes") else: styleYellow("no")) &
                            " (security mode: " & $rt.security.mode & ")")
      of "/session":
        let u = rt.session.totalUsage
        vp.printAboveDock(@[
          "  Session ID : " & rt.session.id,
          (if rt.session.displayName.len > 0: "  Name       : " & rt.session.displayName else: "  Name       : (untitled)"),
          "  File       : " & (if rt.session.filePath.len > 0: rt.session.filePath else: "(in-memory)"),
          "  Entries    : " & $rt.session.entries.len & " (leaf: " & rt.session.leafId & ")",
          "  Tokens     : in=" & $u.inputTokens & " out=" & $u.outputTokens &
            " cacheRead=" & $u.cacheReadTokens & " total=" & $u.totalTokens &
            " ($" & formatFloat(u.costTotal, ffDecimal, 4) & ")",
          ""
        ])
      of "/name":
        if arg.len == 0:
          vp.printAboveDock("  " & styleYellow("Usage: /name <session title>"))
        else:
          rt.session.appendSessionName(arg)
          vp.printAboveDock("  " & styleGreen("✓ Session named: ") & arg)
      of "/new":
        rt.switchSession(newSessionManager(rt.cfg.cwd, rt.sessionsRoot, persist = rt.session.persist))
        vp.restoreTranscript()
        vp.printAboveDock("  " & styleGreen("✓ Started new session ") & styleBold(rt.session.id))
      of "/tree":
        let items = rt.session.buildSessionTreeItems()
        if items.len == 0:
          vp.printAboveDock("  " & styleDim("Session tree is empty."))
        else:
          suspendEditor()
          var opts: seq[QuestionOption] = @[]
          for item in items:
            let indent = "  ".repeat(min(6, item.depth))
            let leafTag = if item.isCurrentLeaf: " ← current" elif item.isActivePath: " ●" else: ""
            opts.add(QuestionOption(label: indent & "[" & item.entryId & "] " & item.roleLabel & leafTag, description: item.preview))
          let chosen = selectSearchableOption("Session tree", opts)
          resumeEditor()
          if chosen >= 0:
            try:
              if rt.session.branchTo(items[chosen].entryId):
                rt.restoreSessionState()
                vp.restoreTranscript()
                vp.printAboveDock("  " & styleGreen("✓ Switched branch leaf to ") & styleBold(items[chosen].entryId))
            except CatchableError as e:
              vp.printAboveDock("  " & styleRed(e.msg))
      of "/rewind":
        var targetId = arg.strip()
        if targetId.len == 0:
          let treeItems = rt.session.buildSessionTreeItems()
          if treeItems.len == 0:
            vp.printAboveDock("  " & styleDim("Session tree is empty."))
            continue
          suspendEditor()
          var opts: seq[QuestionOption] = @[]
          for item in treeItems:
            let indent = "  ".repeat(min(6, item.depth))
            let leafTag = if item.isCurrentLeaf: " ← current" elif item.isActivePath: " ●" else: ""
            opts.add(QuestionOption(
              label: indent & "[" & item.entryId & "] " & item.roleLabel & leafTag,
              description: item.preview))
          let chosen = selectSearchableOption("Rewind conversation and files", opts)
          resumeEditor()
          if chosen < 0:
            continue
          targetId = treeItems[chosen].entryId
        if not rt.session.indexById.hasKey(targetId):
          vp.printAboveDock("  " & styleRed("Unknown session entry: " & targetId))
          continue
        let storeOpt = openFileSnapshotStore(rt.session)
        if storeOpt.isSome and storeOpt.get.hasRewindJournal:
          vp.printAboveDock("  " & styleYellow(
            "! A previous rewind did not finish: " & storeOpt.get.journalPath))
        var plan = RewindPlan(targetEntryId: targetId)
        if storeOpt.isSome:
          plan = planRewind(rt.session, storeOpt.get, targetId)
        vp.printAboveDock("  " & styleBold("Rewind to [" & targetId & "]") &
          " — " & planSummary(plan))
        for action in plan.actions:
          vp.printAboveDock("  " & $action.kind & "  " & action.displayPath &
            (if action.reason.len > 0: " — " & action.reason else: ""))
        for skipped in plan.skipped:
          vp.printAboveDock("  " & styleYellow("skip  " & skipped))
        suspendEditor()
        let confirm = promptQuestionWidget(AskQuestionItem(
          id: "rewind_confirm",
          header: "Rewind",
          question: "Move the conversation branch and restore tracked files? " &
            "Files changed outside Ni are left alone.",
          options: @[
            QuestionOption(label: "Rewind", description: "Apply this rewind"),
            QuestionOption(label: "Cancel", description: "Do nothing")
          ],
          multiSelect: false,
          allowOther: false
        ))
        resumeEditor()
        if confirm.cancelled or confirm.selected.len == 0 or confirm.selected[0] != "Rewind":
          continue
        var res: RewindResult
        if storeOpt.isNone:
          res = RewindResult(targetEntryId: targetId)
          res.branchMoved = rt.session.branchTo(targetId)
          if not res.branchMoved:
            res.errorMessage = "Could not move the session branch."
        else:
          res = applyRewind(rt.session, storeOpt.get, plan, moveFiles = true)
        for file in res.files:
          vp.printAboveDock("  " & $file.status & "  " & file.displayPath &
            (if file.reason.len > 0: " — " & file.reason else: ""))
        if res.errorMessage.len > 0:
          vp.printAboveDock("  " & styleRed("✗ " & res.errorMessage))
        elif res.branchMoved:
          rt.restoreSessionState()
          vp.restoreTranscript()
          vp.printAboveDock("  " & styleGreen("✓ Rewound to ") & styleBold(targetId))
      of "/agents":
        if rt.subagentManager.isNil:
          vp.printAboveDock("  " & styleDim("No subagents have been started in this session."))
          continue
        let parts = arg.strip().splitWhitespace()
        let action = if parts.len > 0: parts[0].toLowerAscii() else: "list"
        case action
        of "list":
          let reply = rt.subagentManager.manage("list_agents", newJObject(), newAbortFlag())
          if reply.isError:
            vp.printAboveDock("  " & styleRed(collectText(reply.content)))
          else:
            try:
              let agents = parseJson(collectText(reply.content)){"agents"}
              if agents.isNil or agents.kind != JArray or agents.len == 0:
                vp.printAboveDock("  " & styleDim("No subagents in this session."))
              else:
                vp.printAboveDock("  " & styleBold("Subagents"))
                for job in agents.items:
                  let id = job{"id"}.getStr()
                  let profile = job{"profile"}.getStr()
                  let status = job{"status"}.getStr()
                  let background = if job{"background"}.getBool(false): " · background" else: ""
                  let tokens = job{"usage", "totalTokens"}.getInt()
                  let branch = job{"worktree", "branch"}.getStr()
                  var line = id & (if profile.len > 0: " · " & profile else: "") &
                    " · " & status & background
                  if tokens > 0: line.add(" · " & $tokens & " tok")
                  if branch.len > 0: line.add(" · " & branch)
                  vp.printAboveDock("  " & line)
            except CatchableError as e:
              vp.printAboveDock("  " & styleRed(e.msg))
        of "stop", "cancel":
          if parts.len < 2:
            vp.printAboveDock("  " & styleYellow("Usage: /agents stop <id>"))
          else:
            let reply = rt.subagentManager.manage("cancel_agent", %*{"id": parts[1]}, newAbortFlag())
            vp.printAboveDock("  " & (if reply.isError: styleRed(collectText(reply.content))
                                     else: styleGreen("✓ `" & parts[1] & "` cancelled.")))
        of "report", "log":
          if parts.len < 2:
            vp.printAboveDock("  " & styleYellow("Usage: /agents report <id>"))
          else:
            let reply = rt.subagentManager.manage("get_agent", %*{"id": parts[1]}, newAbortFlag())
            if reply.isError:
              vp.printAboveDock("  " & styleRed(collectText(reply.content)))
            else:
              try:
                let job = parseJson(collectText(reply.content))
                let output = job{"output"}.getStr()
                let error = job{"error"}.getStr()
                if output.len > 0:
                  for line in output.splitLines():
                    vp.printAboveDock("  " & line)
                if error.len > 0:
                  vp.printAboveDock("  " & styleYellow(error))
                if output.len == 0 and error.len == 0:
                  vp.printAboveDock("  " & styleDim("No report yet."))
              except CatchableError as e:
                vp.printAboveDock("  " & styleRed(e.msg))
        else:
          vp.printAboveDock("  " & styleYellow("Usage: /agents [list|stop <id>|report <id>]"))
      of "/fork":
        var targetId = arg.strip()
        if targetId.len == 0:
          let items = rt.session.buildSessionTreeItems()
          if items.len > 0:
            suspendEditor()
            var opts = @[QuestionOption(label: "Current leaf (" & rt.session.leafId & ")", description: "Duplicate active branch")]
            var entryIds = @[rt.session.leafId]
            for item in items:
              if item.roleLabel in ["user", "assistant"]:
                opts.add(QuestionOption(label: "[" & item.entryId & "] " & item.roleLabel, description: item.preview))
                entryIds.add(item.entryId)
            let ans = promptQuestionWidget(AskQuestionItem(
              id: "fork_entry",
              header: "Fork Session",
              question: "Fork into a new session from which point?",
              options: opts,
              multiSelect: false,
              allowOther: false
            ))
            resumeEditor()
            if ans.cancelled or ans.selected.len == 0:
              continue
            for i, opt in opts.pairs:
              if opt.label == ans.selected[0]:
                targetId = entryIds[i]
                break
        try:
          rt.switchSession(rt.session.forkSessionAtEntry(targetId, rt.sessionsRoot))
          vp.restoreTranscript()
          vp.printAboveDock("  " & styleGreen("✓ Forked into new session ") & styleBold(rt.session.id))
        except IOError, OSError:
          vp.printAboveDock("  " & styleRed(getCurrentExceptionMsg()))
      of "/export":
        try:
          let written = rt.session.exportSessionToFile(arg)
          vp.printAboveDock("  " & styleGreen("✓ Exported session transcript to ") & styleBold(written))
        except CatchableError as e:
          vp.printAboveDock("  " & styleRed("Failed to export session: " & e.msg))
      of "/resume":
        let sessions = listSessions(rt.sessionsRoot, rt.cfg.cwd)
        if sessions.len == 0:
          vp.printAboveDock("  " & styleYellow("No saved sessions found for this workspace."))
        else:
          suspendEditor()
          let chosen = pickSavedSession(sessions)
          resumeEditor()
          if chosen >= 0:
            try:
              rt.switchSession(rt.session.reopenSession(sessions[chosen].filePath))
              vp.restoreTranscript()
              vp.printAboveDock("  " & styleGreen("✓ Resumed session ") & rt.session.id)
              for diagnostic in rt.session.diagnostics:
                vp.printAboveDock("  " & styleYellow(diagnostic))
            except IOError, OSError:
              vp.printAboveDock("  " & styleRed(getCurrentExceptionMsg()))
      of "/compact":
        reporter.report(hsWorking)
        defer: reporter.report(hsIdle)
        vp.workingStarted = getMonoTime()
        vp.setWorkingStatus("Compacting", "summarizing older context")
        vp.redrawDock()
        vp.flushPaint(immediate = true)
        let compactAbort = newAbortFlag()
        var deferredCompact = ""
        compactAbort.onIdle = proc() =
          if vp.fullScreen:
            pollKeysDuringCommand(vp, compactAbort, deferredCompact)
          vp.refreshWorkingPaint()
        let res = rt.compactSession(force = true, abort = compactAbort)
        vp.setWorkingStatus()
        if compactAbort.aborted:
          vp.printAboveDock("  " & styleYellow("Compaction cancelled."))
        elif res.isSome:
          vp.printAboveDock("  " & styleGreen("✓ Compacted session history."))
        else:
          vp.printAboveDock("  " & styleYellow("Nothing to compact (conversation is short or compaction failed)."))
        if deferredCompact.strip().len > 0:
          runDeferredInput(deferredCompact, cols)
      of "/clear":
        discard rt.session.branchTo("")
        rt.restoreSessionState()
        vp.restoreTranscript()
        vp.printAboveDock("  " & styleGreen("✓ Started a clean conversation branch."))
      of "/reload":
        reloadRuntimeResources(rt, vp)
      else:
        vp.printAboveDock("  " & styleYellow("Unknown command '" & cmd & "'. Type /help for available commands."))
      continue

    # 3. Normal user message or `/skill:<name>` -> render user block in the transcript + run docked agent turn
    if vp.fullScreen: vp.beginUserTurn(outcome.displayText, cols)
    runTurn(rawInput)

  0
