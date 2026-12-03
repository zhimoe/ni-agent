# Terminal wordmark and symbols for Ni.

import std/strutils
import ./terminal_io

const
  NiMark* = "◈"
  ThinkingFrames* = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
  NiLogoIndent = 2
  NiWordmark = [
    "██   █  ✦",
    "█ █  █  █",
    "█  █ █  █",
    "█   ██  █",
  ]

proc renderNiLogo*(indent = NiLogoIndent): seq[string] =
  for row in NiWordmark:
    result.add(spaces(indent) & styleBrand(row))
