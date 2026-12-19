import ../../src/openparser/regex/[lexer, parser, compiler, prefilter, vm]
import pkg/regex
import pkg/reni as reniLib

import std/[times, strutils, strformat, os, memfiles, monotimes, re]


type
  EngineKind = enum
    openparser, stdlib, nitely, reni

  BenchResult = object
    engine:    EngineKind
    pattern:   string
    inputDesc: string
    matches:   int
    cpuMs, wallMs, mbPerSec: float
    shapeName: string    ## for openparser; "n/a" for stdlib
    pfKindName: string   ## for openparser; "n/a" for stdlib

var allResults: seq[BenchResult]

proc bench(pattern, inputDesc, input: string; engine = EngineKind.openparser; runs = 1): BenchResult =
  result.pattern   = pattern
  result.inputDesc = inputDesc
  result.engine    = engine

  let inputMb  = input.len.float / 1_000_000.0
  var bestCpu  = high(float)
  var bestWall = initDuration(seconds = int.high)

  case engine
  of openparser:
    let prog = compile(pattern)
    result.shapeName  = $prog.shape
    result.pfKindName = $extractPrefilter(prog).kind

    var vm = initRegexVM(prog)
    discard vm.findAll(input)   # warmup

    for _ in 0 ..< runs:
      vm = initRegexVM(prog)

      let wallT0 = getMonoTime()
      let cpuT0  = cpuTime()
      let ms     = vm.findAll(input)
      let cpuT1  = cpuTime()
      let wallT1 = getMonoTime()

      let cpu  = (cpuT1 - cpuT0) * 1000.0   # seconds → ms
      let wall = wallT1 - wallT0

      if cpu < bestCpu:
        bestCpu      = cpu
        result.matches = ms.len
      if wall < bestWall:
        bestWall = wall

  of stdlib:
    result.shapeName  = "n/a"
    result.pfKindName = "n/a"

    let stdre = re.re(pattern)
    discard re.findAll(input, stdre)

    for _ in 0 ..< runs:
      let wallT0 = getMonoTime()
      let cpuT0  = cpuTime()
      let ms     = findAll(input, stdre)
      let cpuT1  = cpuTime()
      let wallT1 = getMonoTime()

      let cpu  = (cpuT1 - cpuT0) * 1000.0   # seconds → ms
      let wall = wallT1 - wallT0

      if cpu < bestCpu:
        bestCpu      = cpu
        result.matches = ms.len
      if wall < bestWall:
        bestWall = wall

  of nitely:
    result.shapeName  = "n/a"
    result.pfKindName = "n/a"

    let nre = re2(pattern)
    let ms0 = findAll(input, nre)
    discard ms0

    for _ in 0 ..< runs:
      let wallT0 = getMonoTime()
      let cpuT0  = cpuTime()
      let ms     = findAll(input, nre)
      let cpuT1  = cpuTime()
      let wallT1 = getMonoTime()

      let cpu  = (cpuT1 - cpuT0) * 1000.0
      let wall = wallT1 - wallT0

      if cpu < bestCpu:
        bestCpu      = cpu
        result.matches = ms.len
      if wall < bestWall:
        bestWall = wall

  of reni:
    result.shapeName  = "n/a"
    result.pfKindName = "n/a"

    let rre = reniLib.re(pattern)
    # reni's default per-attempt step limit (1M) trips on some 15MB-input
    # patterns; raise it so the scan completes. The limit only costs
    # anything when an attempt actually burns that many steps.
    const reniStepLimit = 100_000_000
    var warm = 0
    for m in reniLib.findAll(input, rre, stepLimit = reniStepLimit):
      inc warm
    discard warm

    for _ in 0 ..< runs:
      let wallT0 = getMonoTime()
      let cpuT0  = cpuTime()
      var c = 0
      for m in reniLib.findAll(input, rre, stepLimit = reniStepLimit):
        inc c
      let cpuT1  = cpuTime()
      let wallT1 = getMonoTime()

      let cpu  = (cpuT1 - cpuT0) * 1000.0
      let wall = wallT1 - wallT0

      if cpu < bestCpu:
        bestCpu      = cpu
        result.matches = c
      if wall < bestWall:
        bestWall = wall

  result.cpuMs    = bestCpu
  result.wallMs   = bestWall.inMicroseconds.float / 1000.0
  result.mbPerSec = inputMb / (bestCpu / 1000.0)

  result.cpuMs    = bestCpu
  result.wallMs   = bestWall.inMicroseconds.float / 1000.0
  result.mbPerSec = inputMb / (bestCpu / 1000.0)

proc printResult(r: BenchResult) =
  echo &"  engine   : {r.engine}"
  echo &"  pattern  : /{r.pattern}/"
  echo &"  shape    : {r.shapeName}"
  echo &"  prefilter: {r.pfKindName}"
  echo &"  input    : {r.inputDesc}"
  echo &"  matches  : {r.matches}"
  echo &"  cpu best : {r.cpuMs:.3f} ms  ({r.mbPerSec:.1f} MB/s)"
  echo &"  wall best: {r.wallMs:.3f} ms"
  echo ""
  allResults.add(r)

proc benchAll(pattern, inputDesc, input: string) =
  ## Run one pattern on all four engines, in summary-table order
  ## (openparser, nitely, stdlib, reni). printSummary groups results
  ## by pattern in consecutive blocks of four, so keep this order.
  printResult bench(pattern, inputDesc, input, openparser)
  printResult bench(pattern, inputDesc, input, nitely)
  printResult bench(pattern, inputDesc, input, stdlib)
  printResult bench(pattern, inputDesc, input, reni)

proc printSummary() =
  echo "\n" & "=".repeat(90)
  echo "  SUMMARY"
  echo "=".repeat(90)
  echo ""
  echo "  Pattern" & " ".repeat(34) & "openparser        nitely          reni            stdlib(PCRE)"
  echo "  " & "-".repeat(112)

  # Group results by pattern (4 results per pattern: openparser, nitely, reni, stdlib)
  var i = 0
  while i < allResults.len:
    let pat = allResults[i].pattern
    var opMs, nlMs, rnMs, stMs: float
    var opMbs, nlMbs, rnMbs, stMbs: float

    for j in i ..< min(i + 4, allResults.len):
      if allResults[j].pattern == pat:
        case allResults[j].engine
        of openparser:
          opMs = allResults[j].cpuMs
          opMbs = allResults[j].mbPerSec
        of nitely:
          nlMs = allResults[j].cpuMs
          nlMbs = allResults[j].mbPerSec
        of reni:
          rnMs = allResults[j].cpuMs
          rnMbs = allResults[j].mbPerSec
        of stdlib:
          stMs = allResults[j].cpuMs
          stMbs = allResults[j].mbPerSec

    let winnerMs = min(opMs, min(nlMs, min(rnMs, stMs)))
    let patShort = if pat.len > 36: pat[0 ..< 33] & "..." else: pat

    proc fmtCol(ms, mbs, winnerMs: float): string =
      let tag = if ms == winnerMs: "*" else: " "
      tag & $ms.formatFloat(ffDecimal, 1).alignLeft(7) & "ms " & $mbs.formatFloat(ffDecimal, 1).alignLeft(7) & "MB/s"

    echo "  " & patShort.alignLeft(38) & fmtCol(opMs, opMbs, winnerMs).alignLeft(26) &
         fmtCol(nlMs, nlMbs, winnerMs).alignLeft(26) & fmtCol(rnMs, rnMbs, winnerMs).alignLeft(26) &
         fmtCol(stMs, stMbs, winnerMs)
    i += 4

  echo ""
  echo "  * = fastest engine for this pattern"
  echo ""

proc section(title: string) =
  echo "\n" & "=".repeat(56)
  echo "  " & title
  echo "=".repeat(56)

# ---------------------------------------------------------------------------
# Load input
# ---------------------------------------------------------------------------

if paramCount() < 1:
  echo "Usage: bench <path/to/header.h>"
  quit(1)

let path = paramStr(1)
if not fileExists(path):
  echo "File not found: " & path
  quit(1)

var mf       = memfiles.open(path, fmRead)
let inputLen = int(mf.size)
var input    = newString(inputLen)
if inputLen > 0:
  copyMem(addr input[0], mf.mem, inputLen)
memfiles.close(mf)

let lineCount = input.count('\n') + 1
echo &"\nLoaded : {path}"
echo &"Size   : {inputLen} bytes  ({inputLen.float/1_000_000:.2f} MB)  {lineCount} lines"

# ---------------------------------------------------------------------------
# Benchmark suite — patterns tuned for C headers
# ---------------------------------------------------------------------------

section("Identifier patterns")
benchAll(r"[a-zA-Z_]\w*",          path, input)  # identifiers
benchAll(r"[A-Z_][A-Z0-9_]{2,}",   path, input)  # macros / constants

section("Type & declaration patterns")
benchAll(r"typedef\s+\w+\s+\w+",    path, input)
benchAll(r"struct\s+[a-zA-Z_]\w*",  path, input)
benchAll(r"enum\s+[a-zA-Z_]\w*",    path, input)
benchAll(r"(unsigned|signed)\s+\w+", path, input)

section("Function signatures")
benchAll(r"[a-zA-Z_]\w*\s*\([^)]*\)", path, input)  # any call/decl
benchAll(r"\w+\s+\w+\s*\([^)]*\);",   path, input)  # forward decl

section("Preprocessor directives")
benchAll(r"#define\s+\w+",                    path, input)
benchAll("\"#include\\s*[<\\\"][^>\\\"]+[>\\\"]\"", path, input)
benchAll(r"#ifdef\s+\w+|#ifndef\s+\w+",       path, input)

section("Literals & constants")
benchAll(r"0[xX][0-9a-fA-F]+",   path, input)  # hex literals
benchAll(r"\d+[uUlL]*",          path, input)  # int literals
benchAll("\"[^\"]*\"",           path, input)  # string literals

section("Comments")
benchAll(r"//[^\n]*",               path, input)  # line comments
benchAll(r"/\*[^*]*\*+([^/*][^*]*\*+)*/", path, input)  # block comments

section("Pointer & reference patterns")
benchAll(r"\w+\s*\*+\s*\w+",        path, input)
benchAll(r"const\s+\w+\s*\*",       path, input)

section("Anchored / worst-case patterns")
# NOTE: reni follows Oniguruma anchor semantics (^/$ match at line
# boundaries; \A/\z are the string anchors), so its match counts differ
# from the string-anchored engines on the two rows below. The patterns
# are kept identical across engines for comparability.
benchAll(r"^#",                     path, input)  # lines starting with #
benchAll(r";\s*$",                  path, input)  # lines ending with ;

section("Word boundaries")
benchAll(r"\b[A-Z][a-z]+\b",                path, input)  # CamelCase words
benchAll(r"\b\w+_\w+\b",                    path, input)  # snake_case names
benchAll(r"\b(int|void|char|static|extern)\b", path, input)  # C keywords

section("Alternation & groups")
benchAll(r"(?:static|inline|extern)\s+",          path, input)  # non-capturing alternation
benchAll(r"(unsigned|signed|const|volatile)\s+\w+", path, input)  # qualifier alternation
benchAll(r"(\w+\s+){1,3}\w+",                      path, input)  # quantified group

section("Lazy quantifiers")
benchAll("\".*?\"",     path, input)  # lazy string literal
benchAll(r"\(.*?\)",    path, input)  # shortest parenthesised span
benchAll(r"'[^']*'",    path, input)  # single-quoted spans
benchAll(r"<[^>]+>",    path, input)  # angle-bracket spans (<...> includes, generics)

section("Bounded quantifiers")
benchAll(r"\w{4,}",            path, input)  # long words (n, minimum)
benchAll(r"\b\d{2,4}\b",       path, input)  # 2-4 digit numbers
benchAll(r"[0-9a-fA-F]{8,}",   path, input)  # long hex runs

section("Character classes & tokens")
benchAll(r"\b\d+\.\d+\b",       path, input)  # decimal floats
benchAll(r"\S+",                path, input)  # non-whitespace tokens
# NOTE: a bare `[ \t]+` row was dropped here: reni needs ~100 s for it
# on the 15 MB header (quadratic scan), which dominates every run.
benchAll(r"\.[a-zA-Z_]\w*",     path, input)  # member access (dense in JS)

section("Assignments & lookahead")
benchAll(r"\w+\s*=\s*\d+",  path, input)  # numeric assignment (inner literal '=')
benchAll(r"\b\w+(?=\()",     path, input)  # function names via lookahead

section("Inline flags")
benchAll(r"(?i)typedef\s+\w+", path, input)  # case-insensitive literal prefix

section("No-match patterns (full scan)")
benchAll(r"zzqq_notfound_\w+", path, input)  # absent literal: pure prefilter scan
benchAll(r"namespace\s+\w+",   path, input)  # absent keyword in C/JS inputs

printSummary()
