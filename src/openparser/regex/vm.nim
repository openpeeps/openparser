# A collection of tiny parsers and dumpers
#
# (c) 2026 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/openparser

import std/[strutils, strformat, bitops, sequtils]
import ./[compiler, prefilter, simd, parser, lexer]
import ./jit/compiler as jitcore
export compiler

type
  Captures*    = seq[int]

  CaptureGroup* = object
    index*:  int     ## 0 = whole match, 1..n = numbered groups
    start*:  int
    stop*:   int
    matched*: bool   ## false when an optional group did not participate

  MatchResult* = object
    matched*:  bool
    start*:    int
    stop*:     int
    captures*: Captures

  Replacer* = proc(m: MatchResult, input: string): string {.closure.}
    ## Callback for `replace`: given a match, return its replacement text.

  RThread = object
    pc:   int
    caps: Captures

  BacktrackKind = enum btAlt, btCut

  BacktrackEntry = object
    ## One stack frame of the backtracking interpreter: either a split
    ## alternative to retry (btAlt, with the thread state at push time)
    ## or an atomic-group cut marker (btCut).
    kind: BacktrackKind
    pc:   int
    pos:  int
    caps: Captures
    seen: seq[bool]

  #
  # Compact bitset over program counters — zero-allocation NFA fast path
  #
  PcSet = object
    bits: seq[uint64]

  RegexVM* = object
    prog:      Program
    visited:   seq[uint32]
    gen:       uint32
    prefilter: Prefilter        ## cached after init

    # reusable PcSets (allocated once per VM, cleared per exec call)
    pcCur:     PcSet
    pcNxt:     PcSet

    # JIT compiled matcher; fn == nil when unsupported or disabled.
    # When active, find/findAll verify SIMD-prefilter candidates with it
    # and match() uses it with the context full-match flag instead of
    # the Pike VM. One compilation serves both anchored and unanchored
    # modes (see JitCtx.fullFlag).
    jit:       jitcore.CompiledJit
#
# PcSet operations
#

proc initPcSet(n: int): PcSet {.inline.} =
  result.bits = newSeq[uint64]((n + 63) div 64)

proc inclPc(s: var PcSet, pc: int) {.inline.} =
  s.bits[pc shr 6] = s.bits[pc shr 6] or (1u64 shl (pc and 63))

proc hasPc(s: PcSet, pc: int): bool {.inline.} =
  (s.bits[pc shr 6] and (1u64 shl (pc and 63))) != 0

proc clearPcSet(s: var PcSet) {.inline.} =
  for i in 0 ..< s.bits.len: s.bits[i] = 0

proc anyPc(s: PcSet): bool {.inline.} =
  for w in s.bits:
    if w != 0: return true
  false

proc noMatch*(): MatchResult {.inline.} =
  MatchResult(matched: false, start: -1, stop: -1)

proc advanceAfterMatch(start, stop: int): int {.inline.} =
  ## Next search position after yielding a match: empty matches must
  ## advance by one so `matches` cannot yield the same span forever.
  if stop > start: stop else: stop + 1

proc matchEscapeClass(cls: char, ch: char): bool {.inline.} =
  case cls
  of 'd': ch in {'0'..'9'}
  of 'D': ch notin {'0'..'9'}
  of 'w': ch in {'a'..'z','A'..'Z','0'..'9','_'}
  of 'W': ch notin {'a'..'z','A'..'Z','0'..'9','_'}
  of 's': ch in {' ', '\t', '\n', '\r', '\f', '\v'}
  of 'S': ch notin {' ', '\t', '\n', '\r', '\f', '\v'}
  else:   false

proc matchCharClass(cls: CompiledClass, ch: char): bool {.inline.} =
  let b = ch.byte
  let hit = (cls.bitmap[b shr 3] and (1u8 shl (b and 7))) != 0
  result = if cls.negated: not hit else: hit

proc isWordChar(ch: char): bool {.inline.} =
  ch in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc wordBoundaryAt(input: string, pos, inputLen: int): bool {.inline.} =
  ## True when pos sits on a \b boundary: exactly one side holds a word char.
  let left  = pos > 0 and isWordChar(input[pos - 1])
  let right = pos < inputLen and isWordChar(input[pos])
  left != right

proc backrefMatchLen(caps: Captures, idx: int, input: string,
                     pos: int): int =
  ## Length of the text group `idx` (1-based) captured, if it matches
  ## `input` at `pos`; -1 when the group did not participate or the
  ## text differs. Used by the backtracking VM and assertion sub-runs.
  let slot = 2 * (idx - 1)
  if idx < 1 or slot + 1 >= caps.len: return -1
  let lo = caps[slot]
  let hi = caps[slot + 1]
  if lo < 0 or hi < lo: return -1
  let n = hi - lo
  if pos + n > input.len: return -1
  for k in 0 ..< n:
    if input[pos + k] != input[lo + k]: return -1
  n

proc anchorStartAt(input: string, pos: int, multiLine: bool): bool {.inline.} =
  ## '^' assertion: start of input, or (multiline) just after a '\n'.
  pos == 0 or (multiLine and pos > 0 and input[pos - 1] == '\n')

proc anchorEndAt(input: string, pos, inputLen: int,
                 multiLine: bool): bool {.inline.} =
  ## '$' assertion: end of input, or (multiline) just before a '\n'.
  ## Non-multiline follows PCRE/Python LF semantics: also matches just
  ## before a trailing '\n' at the very end. '\r\n' is '\r' plus the
  ## terminator, and a lone trailing '\r' never counts. The JIT emits
  ## the same two cases in emitAnchorEnd.
  if pos == inputLen: return true
  if pos > inputLen: return false
  if multiLine:
    input[pos] == '\n'
  elif input[pos] == '\n':
    pos == inputLen - 1
  else:
    false


proc initRegexVM*(prog: Program): RegexVM =
  let n = prog.instrs.len + 1
  result.prog      = prog
  result.visited   = newSeq[uint32](n)
  result.gen       = 0
  result.prefilter = extractPrefilter(prog)
  result.pcCur     = initPcSet(n)
  result.pcNxt     = initPcSet(n)
  when not defined(noRegexJit):
    # Programs with epsilon cycles get fn == nil here and keep using the
    # interpreter below. The x86-64 backend speaks Win64 on Windows.
    result.jit = jitcore.compileRegex(prog)

proc closeRegexVM*(vm: var RegexVM) =
  ## Release JIT resources held by the VM. Safe to call multiple times.
  vm.jit.freeJit()

proc hasJit(vm: RegexVM): bool {.inline.} =
  when defined(noRegexJit): false else: vm.jit.fn != nil

#
# Lookahead assertion evaluation
#
# A lookahead body is compiled as a sub-program in `prog.asserts` with
# the same capture-slot layout as the enclosing program. Running it
# anchored at the current position answers the assertion; captures it
# recorded merge into the enclosing thread on positive success.
# This is a plain priority-ordered Pike loop (no skip loops, no JIT).
# Linear bodies (see classifyLinearAssert in compiler.nim) never get
# here: evalAssertion evaluates their byte tests inline, which also
# keeps trivial lookaheads out of the sub-VM in the backtracking VM.
# The JIT emits the same linear tests natively (see jit/compiler.nim).
#

proc execAssertProg(prog: Program, input: string, startPos: int,
                     outerCaps: Captures): MatchResult

proc evalAssertion(owner: Program, idx, width: int, neg, behind: bool,
                   input: string, pos: int,
                   outerCaps: Captures): tuple[passed: bool,
                                               r: MatchResult]

proc execBacktrackProg(prog: Program, input: string, startPos,
                       startPc: int, outerCaps: Captures): MatchResult

proc assertClosure(prog: Program, queue: var seq[RThread], t: RThread,
                   inputPos, inputLen: int, input: string,
                   visited: var seq[uint32], gen: uint32) =
  if t.pc < 0 or t.pc >= prog.instrs.len: return
  if visited[t.pc] == gen: return
  visited[t.pc] = gen
  let ins = prog.instrs[t.pc]
  template next(newPc: int) =
    assertClosure(prog, queue, RThread(pc: newPc, caps: t.caps),
                  inputPos, inputLen, input, visited, gen)
  template nextT(nt: RThread) =
    assertClosure(prog, queue, nt, inputPos, inputLen, input, visited, gen)
  case ins.op
  of opJmp:
    next(ins.arg1)
  of opSplit:
    next(ins.arg1); next(ins.arg2)
  of opSplitLazy:
    next(ins.arg2); next(ins.arg1)
  of opSave:
    var t2 = t
    if ins.arg1 >= 0 and ins.arg1 < t2.caps.len:
      t2.caps[ins.arg1] = inputPos
    t2.pc = t.pc + 1
    nextT(t2)
  of opProgress:
    next(t.pc + 1)
  of opAnchorStart:
    if anchorStartAt(input, inputPos, ins.neg): next(t.pc + 1)
  of opAnchorEnd:
    if anchorEndAt(input, inputPos, inputLen, ins.neg): next(t.pc + 1)
  of opWordBoundary:
    if wordBoundaryAt(input, inputPos, inputLen) != ins.neg:
      next(t.pc + 1)
  of opLookahead, opLookbehind:
    if ins.arg1 >= 0 and ins.arg1 < prog.asserts.len:
      let (passed, r) = evalAssertion(prog, ins.arg1, ins.arg2, ins.neg,
                                      ins.op == opLookbehind, input,
                                      inputPos, t.caps)
      if passed:
        var t2 = t
        if r.matched:
          # Merge captures recorded inside the assertion (same slot
          # layout); slots the sub-run left at -1 keep outer values.
          let n = min(t2.caps.len, r.captures.len)
          for i in 0 ..< n:
            if r.captures[i] >= 0: t2.caps[i] = r.captures[i]
        t2.pc = t.pc + 1
        nextT(t2)
  else:
    queue.add(t)

proc execAssertProg(prog: Program, input: string, startPos: int,
                    outerCaps: Captures): MatchResult =
  ## Run `prog` anchored at `startPos` (prefix match: any end position
  ## counts). Mirrors execFull's priority rules so captures inside a
  ## lookahead obey greedy/lazy ordering. `outerCaps` seeds the capture
  ## slots so backreferences inside the assertion can refer to groups
  ## captured before it (same slot layout by construction).
  if prog.hasAtomic or prog.hasBackref:
    return execBacktrackProg(prog, input, startPos, 0, outerCaps)
  let inputLen = input.len
  var visited = newSeq[uint32](prog.instrs.len + 1)
  var gen: uint32 = 1
  var cur, nxt: seq[RThread]
  let initCaps = if outerCaps.len == prog.numCaptures * 2:
                   outerCaps
                 else:
                   newSeqWith(prog.numCaptures * 2, -1)
  assertClosure(prog, cur, RThread(pc: 0, caps: initCaps),
                startPos, inputLen, input, visited, gen)
  result = noMatch()
  var sp = startPos
  while true:
    inc gen
    nxt.setLen(0)
    let ch = if sp < inputLen: input[sp] else: '\0'
    let atEnd = sp == inputLen
    var nxtHasThread = false
    for t in cur:
      if t.pc < 0 or t.pc >= prog.instrs.len: continue
      let ins = prog.instrs[t.pc]
      case ins.op
      of opMatch:
        if not nxtHasThread:
          return MatchResult(matched: true, start: startPos,
                             stop: sp, captures: t.caps)
        if not result.matched or sp > result.stop:
          result = MatchResult(matched: true, start: startPos,
                               stop: sp, captures: t.caps)
      of opChar:
        if not atEnd and ord(ch) == ins.arg1:
          assertClosure(prog, nxt, RThread(pc: t.pc + 1, caps: t.caps),
                        sp + 1, inputLen, input, visited, gen)
          nxtHasThread = true
      of opAnyChar:
        if not atEnd and ch != '\n':
          assertClosure(prog, nxt, RThread(pc: t.pc + 1, caps: t.caps),
                        sp + 1, inputLen, input, visited, gen)
          nxtHasThread = true
      of opAnyCharAll:
        if not atEnd:
          assertClosure(prog, nxt, RThread(pc: t.pc + 1, caps: t.caps),
                        sp + 1, inputLen, input, visited, gen)
          nxtHasThread = true
      of opEscapeClass:
        if not atEnd and matchEscapeClass(char(ins.arg1), ch):
          assertClosure(prog, nxt, RThread(pc: t.pc + 1, caps: t.caps),
                        sp + 1, inputLen, input, visited, gen)
          nxtHasThread = true
      of opCharClass:
        if not atEnd and ins.arg1 >= 0 and ins.arg1 < prog.classes.len and
           matchCharClass(prog.classes[ins.arg1], ch):
          assertClosure(prog, nxt, RThread(pc: t.pc + 1, caps: t.caps),
                        sp + 1, inputLen, input, visited, gen)
          nxtHasThread = true
      of opBackref:
        let n = backrefMatchLen(t.caps, ins.arg1, input, sp)
        if n >= 0:
          assertClosure(prog, nxt, RThread(pc: t.pc + 1, caps: t.caps),
                        sp + n, inputLen, input, visited, gen)
          nxtHasThread = true
      else:
        discard
    if atEnd: break
    if nxt.len == 0: break
    cur = nxt
    inc sp

proc evalLinearAssert(tests: seq[AssertTest], input: string,
                      startPos: int): bool {.inline.} =
  ## True iff every byte test passes at consecutive positions from
  ## `startPos`. Out-of-input positions fail (mirrors the consuming
  ## ops' end-of-input behavior in execAssertProg).
  if startPos + tests.len > input.len:
    return false
  for i, t in tests:
    let ch = input[startPos + i]
    case t.kind
    of atChar:
      if ord(ch) != t.arg1: return false
    of atClass:
      if not matchCharClass(t.cls, ch): return false
    of atEscape:
      if not matchEscapeClass(char(t.arg1), ch): return false
    of atAny:
      if ch == '\n': return false
    of atAnyAll:
      discard
  true

proc evalAssertion(owner: Program, idx, width: int, neg, behind: bool,
                     input: string, pos: int,
                     outerCaps: Captures): tuple[passed: bool,
                                                 r: MatchResult] =
  ## Evaluate one opLookahead/opLookbehind against `owner.asserts[idx]`.
  ## Returns whether the assertion passes at `pos`, plus the sub-run
  ## result (for capture merging on positive success).
  ##
  ## Linear bodies (see classifyLinearAssert) are evaluated inline:
  ## no captures exist to merge, so the returned captures are the
  ## outer ones unchanged.
  if idx >= 0 and idx < owner.assertInfo.len and
     owner.assertInfo[idx].len > 0:
    let tests = owner.assertInfo[idx]
    let start = if behind: pos - tests.len else: pos
    let matched = start >= 0 and evalLinearAssert(tests, input, start)
    let r = if matched:
              MatchResult(matched: true, start: start,
                          stop: start + tests.len, captures: outerCaps)
            else:
              noMatch()
    return (matched != neg, r)
  if behind:
    if pos < width:
      return (neg, noMatch())
    let r = execAssertProg(owner.asserts[idx], input, pos - width,
                               outerCaps)
    let matchedExact = r.matched and r.stop == pos
    (matchedExact != neg, r)
  else:
    let r = execAssertProg(owner.asserts[idx], input, pos, outerCaps)
    (r.matched != neg, r)

proc addEpsilon(vm: var RegexVM, nxt: var PcSet,
                pc, inputPos, inputLen: int; input: string) =
  # Follow all epsilon transitions from `pc`, parking consuming PCs into `nxt`.
  # vm.visited[pc] == vm.gen prevents re-entry within a single closure step.
  if pc < 0 or pc >= vm.prog.instrs.len: return
  if vm.visited[pc] == vm.gen: return
  vm.visited[pc] = vm.gen

  let ins = vm.prog.instrs[pc]
  case ins.op
  of opJmp:
    addEpsilon(vm, nxt, ins.arg1, inputPos, inputLen, input)
  of opSplit:
    addEpsilon(vm, nxt, ins.arg1, inputPos, inputLen, input)
    addEpsilon(vm, nxt, ins.arg2, inputPos, inputLen, input)
  of opSplitLazy:
    addEpsilon(vm, nxt, ins.arg2, inputPos, inputLen, input)
    addEpsilon(vm, nxt, ins.arg1, inputPos, inputLen, input)
  of opSave, opProgress:
    addEpsilon(vm, nxt, pc + 1, inputPos, inputLen, input)
  of opAnchorStart:
    if anchorStartAt(input, inputPos, ins.neg):
      addEpsilon(vm, nxt, pc + 1, inputPos, inputLen, input)
  of opAnchorEnd:
    if anchorEndAt(input, inputPos, inputLen, ins.neg):
      addEpsilon(vm, nxt, pc + 1, inputPos, inputLen, input)
  of opWordBoundary:
    let isBnd = wordBoundaryAt(input, inputPos, inputLen)
    if isBnd != ins.neg:
      addEpsilon(vm, nxt, pc + 1, inputPos, inputLen, input)
  of opLookahead, opLookbehind:
    # Fast path (no captures anywhere): boolean check only.
    if ins.arg1 >= 0 and ins.arg1 < vm.prog.asserts.len:
      let (passed, _) = evalAssertion(vm.prog, ins.arg1, ins.arg2,
                                      ins.neg, ins.op == opLookbehind,
                                      input, inputPos, @[])
      if passed:
        addEpsilon(vm, nxt, pc + 1, inputPos, inputLen, input)
  else:
    nxt.inclPc(pc)   ## consuming instruction — park for character step

proc execFast(vm: var RegexVM, input: string, startPos: int): MatchResult =
  let prog     = addr vm.prog
  let inputLen = input.len

  clearPcSet(vm.pcCur)
  clearPcSet(vm.pcNxt)
  inc vm.gen
  addEpsilon(vm, vm.pcCur, 0, startPos, inputLen, input)

  result = noMatch()
  var sp = startPos

  while true:
    inc vm.gen

    # Fast-path: if the ONLY active thread is a greedy loop whose exit
    # successor is safe, use SIMD to jump straight to the stop point.
    # Any other shape (multi-thread, backtracking needed) runs the generic NFA.
    block skipFastPath:
      var count = 0
      var onlyPc = -1
      for wordIdx in 0 ..< vm.pcCur.bits.len:
        var word = vm.pcCur.bits[wordIdx]
        while word != 0:
          let bit = countTrailingZeroBits(word)
          onlyPc = wordIdx * 64 + bit
          word   = word and (word - 1)
          inc count
          if count > 1: break skipFastPath
      if count == 1 and onlyPc >= 0 and onlyPc < prog.instrs.len:
        let loop = skipLoopInfo(prog[], onlyPc)
        if loop.ok and skipLoopIsSafe(prog[], loop):
          var hit = -1
          case loop.kind
          of slkByte:
            hit = scanByte(input, sp, inputLen, loop.stopCh)
          of slkNonWord:
            hit = scanNonWordChar(input, sp, inputLen)
          of slkNonDigit:
            hit = scanNonDigit(input, sp, inputLen)
          of slkNonSpace:
            hit = scanNonSpace(input, sp, inputLen)
          of slkNonUpperDigitUnder:
            hit = scanNonUpperDigitUnder(input, sp, inputLen)
          of slkChar, slkNone:
            discard  # slkChar is JIT-only; skipLoopInfo never produces it
          if hit >= 0:
            sp = hit
            clearPcSet(vm.pcCur)
            inc vm.gen
            addEpsilon(vm, vm.pcCur, loop.exit, sp, inputLen, input)
            continue
          else:
            # No stop char found — loop consumes entire rest of input
            sp = inputLen
            clearPcSet(vm.pcCur)
            inc vm.gen
            addEpsilon(vm, vm.pcCur, loop.exit, sp, inputLen, input)
            continue

    let ch    = if sp < inputLen: input[sp] else: '\0'
    let atEnd = sp == inputLen
    clearPcSet(vm.pcNxt)

    for wordIdx in 0 ..< vm.pcCur.bits.len:
      var word = vm.pcCur.bits[wordIdx]
      while word != 0:
        let bit = countTrailingZeroBits(word)
        let pc  = wordIdx * 64 + bit
        word    = word and (word - 1)
        if pc >= prog.instrs.len: continue
        let ins = prog.instrs[pc]
        case ins.op
        of opMatch:
          if not result.matched or sp > result.stop:
            result = MatchResult(matched: true, start: startPos,
                                 stop: sp, captures: @[])
        of opChar:
          if not atEnd and ord(ch) == ins.arg1:
            addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
        of opAnyChar:
          if not atEnd and ch != '\n':
            addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
        of opAnyCharAll:
          if not atEnd:
            addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
        of opEscapeClass:
          if not atEnd and matchEscapeClass(char(ins.arg1), ch):
            addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
        of opCharClass:
          if not atEnd and matchCharClass(prog.classes[ins.arg1], ch):
            addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
        else: discard

    if atEnd: break
    if not anyPc(vm.pcNxt): break
    swap(vm.pcCur, vm.pcNxt)
    inc sp
#
# Epsilon closure
#
proc addRThread(vm: var RegexVM, queue: var seq[RThread],
                t: RThread, inputPos, inputLen: int; input: string) =
  if t.pc < 0 or t.pc >= vm.prog.instrs.len: return
  if vm.visited[t.pc] == vm.gen: return
  vm.visited[t.pc] = vm.gen

  let ins = vm.prog.instrs[t.pc]
  template next(newPc: int) =
    addRThread(vm, queue, RThread(pc: newPc, caps: t.caps),
               inputPos, inputLen, input)
  template nextT(th: RThread) =
    addRThread(vm, queue, th, inputPos, inputLen, input)

  case ins.op
  of opJmp:      next(ins.arg1)
  of opSplit:    next(ins.arg1); next(ins.arg2)
  of opSplitLazy: next(ins.arg2); next(ins.arg1)
  of opSave:
    var t2 = t; t2.caps[ins.arg1] = inputPos; t2.pc = t.pc + 1; nextT(t2)
  of opProgress: next(t.pc + 1)
  of opAnchorStart:
    if anchorStartAt(input, inputPos, ins.neg): next(t.pc + 1)
  of opAnchorEnd:
    if anchorEndAt(input, inputPos, inputLen, ins.neg): next(t.pc + 1)
  of opWordBoundary:
    let isBnd = wordBoundaryAt(input, inputPos, inputLen)
    if isBnd != ins.neg:
      next(t.pc + 1)
  of opLookahead, opLookbehind:
    if ins.arg1 >= 0 and ins.arg1 < vm.prog.asserts.len:
      let (passed, r) = evalAssertion(vm.prog, ins.arg1, ins.arg2,
                                      ins.neg, ins.op == opLookbehind,
                                      input, inputPos, t.caps)
      if passed:
        var t2 = t
        if r.matched:
          let n = min(t2.caps.len, r.captures.len)
          for i in 0 ..< n:
            if r.captures[i] >= 0: t2.caps[i] = r.captures[i]
        t2.pc = t.pc + 1
        nextT(t2)
  else:
    queue.add(t)

proc execFull(vm: var RegexVM, input: string, startPos: int,
               startPc = 0): MatchResult =
  let inputLen = input.len
  var cur, nxt: seq[RThread]
  # Initialize all slots to -1 so unmatched optional groups are detectable.
  # A slot value of 0 is a valid position (start of string), so we cannot
  # use 0 as the sentinel — only -1 is unambiguous.
  let initCaps = newSeqWith(vm.prog.numCaptures * 2, -1)

  inc vm.gen
  addRThread(vm, cur, RThread(pc: startPc, caps: initCaps),
             startPos, inputLen, input)

  result = noMatch()
  var sp = startPos

  while true:
    inc vm.gen

    # Fast-path: the only live thread is parked in a simple greedy loop
    # whose exit successor is safe — SIMD-jump straight to the stop
    # position instead of stepping char by char. Recognized loop bodies
    # ([^X]*, \w+/\d+/\s+ and their *-forms) contain no opSave, so the
    # capture vector passes through untouched.
    block skipFastPath:
      if cur.len == 1:
        let pc0 = cur[0].pc
        if pc0 >= 0 and pc0 < vm.prog.instrs.len:
          let loop = skipLoopInfo(vm.prog, pc0)
          if loop.ok and skipLoopIsSafe(vm.prog, loop):
            var hit = -1
            case loop.kind
            of slkByte:
              hit = scanByte(input, sp, inputLen, loop.stopCh)
            of slkNonWord:
              hit = scanNonWordChar(input, sp, inputLen)
            of slkNonDigit:
              hit = scanNonDigit(input, sp, inputLen)
            of slkNonSpace:
              hit = scanNonSpace(input, sp, inputLen)
            of slkNonUpperDigitUnder:
              hit = scanNonUpperDigitUnder(input, sp, inputLen)
            of slkChar, slkNone:
              discard  # slkChar is JIT-only; skipLoopInfo never produces it
            if hit >= 0:
              sp = hit
            else:
              # No stop char — loop consumes the entire rest of input
              sp = inputLen
            inc vm.gen
            nxt.setLen(0)
            addRThread(vm, nxt, RThread(pc: loop.exit, caps: cur[0].caps),
                       sp, inputLen, input)
            swap(cur, nxt)
            continue

    nxt.setLen(0)

    let ch    = if sp < inputLen: input[sp] else: '\0'
    let atEnd = sp == inputLen

    ## Track whether any consuming thread fires before opMatch is seen.
    ## If opMatch is seen while nxtHasThread=false, that thread has the
    ## highest priority and wins immediately (correct for lazy quantifiers).
    ## If consuming threads fire first, opMatch records but doesn't stop
    ## (correct for greedy quantifiers).
    var nxtHasThread = false

    for t in cur:
      if t.pc < 0 or t.pc >= vm.prog.instrs.len: continue
      let ins = vm.prog.instrs[t.pc]
      case ins.op
      of opMatch:
        if not nxtHasThread:
          ## Highest-priority thread matched — return immediately.
          ## For lazy: match thread was added before consume thread (SPLIT_LAZY
          ## adds exit first), so this fires before any extend thread.
          ## For greedy: consume thread was added first, so nxtHasThread=true
          ## by the time we reach opMatch, so we fall to the else branch.
          return MatchResult(matched: true, start: startPos,
                             stop: sp, captures: t.caps)
        else:
          ## A consuming thread already extended — record but keep going.
          if not result.matched or sp > result.stop:
            result = MatchResult(matched: true, start: startPos,
                                 stop: sp, captures: t.caps)
      of opChar:
        if not atEnd and ord(ch) == ins.arg1:
          addRThread(vm, nxt, RThread(pc: t.pc+1, caps: t.caps),
                     sp+1, inputLen, input)
          nxtHasThread = true
      of opAnyChar:
        if not atEnd and ch != '\n':
          addRThread(vm, nxt, RThread(pc: t.pc+1, caps: t.caps),
                     sp+1, inputLen, input)
          nxtHasThread = true
      of opAnyCharAll:
        if not atEnd:
          addRThread(vm, nxt, RThread(pc: t.pc+1, caps: t.caps),
                     sp+1, inputLen, input)
          nxtHasThread = true
      of opEscapeClass:
        if not atEnd and matchEscapeClass(char(ins.arg1), ch):
          addRThread(vm, nxt, RThread(pc: t.pc+1, caps: t.caps),
                     sp+1, inputLen, input)
          nxtHasThread = true
      of opCharClass:
        if not atEnd and matchCharClass(vm.prog.classes[ins.arg1], ch):
          addRThread(vm, nxt, RThread(pc: t.pc+1, caps: t.caps),
                     sp+1, inputLen, input)
          nxtHasThread = true
      else: discard

    if atEnd: break
    if nxt.len == 0: break
    cur = nxt
    inc sp

#
# Backtracking interpreter (atomic groups / possessive quantifiers)
#
# The Pike VM explores all threads in parallel and cannot express
# "commit to this alternative". Programs using (?>...) or possessive
# quantifiers therefore run here: a classic priority-ordered DFS over
# an explicit stack. opAtomicBegin pushes a cut marker; opAtomicEnd
# discards every alternative pushed since the marker. Epsilon cycles
# are cut by a per-segment visited set (`seen`, snapshotted with each
# alternative and reset whenever input is consumed). Worst case is
# still exponential for pathological non-atomic sub-patterns, exactly
# like the JIT this replaces semantics for.
#
proc execBacktrackProg(prog: Program, input: string, startPos,
                       startPc: int, outerCaps: Captures): MatchResult =
  let inputLen = input.len
  let nInstr = prog.instrs.len
  var pc = startPc
  var pos = startPos
  var caps = if outerCaps.len == prog.numCaptures * 2:
               outerCaps
             else:
               newSeqWith(prog.numCaptures * 2, -1)
  var seen = newSeq[bool](nInstr)
  var stack: seq[BacktrackEntry] = @[]

  template backtrack() =
    var restored = false
    while stack.len > 0 and not restored:
      let e = stack.pop()
      if e.kind == btAlt:
        pc = e.pc
        pos = e.pos
        caps = e.caps
        seen = e.seen
        restored = true
    if not restored:
      return noMatch()

  while true:
    if pc < 0 or pc >= nInstr:
      backtrack()
      continue
    let ins = prog.instrs[pc]
    case ins.op
    of opChar:
      if pos < inputLen and ord(input[pos]) == ins.arg1:
        inc pc; inc pos; seen = newSeq[bool](nInstr)
      else:
        backtrack()
    of opAnyChar:
      if pos < inputLen and input[pos] != '\n':
        inc pc; inc pos; seen = newSeq[bool](nInstr)
      else:
        backtrack()
    of opAnyCharAll:
      if pos < inputLen:
        inc pc; inc pos; seen = newSeq[bool](nInstr)
      else:
        backtrack()
    of opEscapeClass:
      if pos < inputLen and
         matchEscapeClass(char(ins.arg1), input[pos]):
        inc pc; inc pos; seen = newSeq[bool](nInstr)
      else:
        backtrack()
    of opCharClass:
      if pos < inputLen and ins.arg1 >= 0 and
         ins.arg1 < prog.classes.len and
         matchCharClass(prog.classes[ins.arg1], input[pos]):
        inc pc; inc pos; seen = newSeq[bool](nInstr)
      else:
        backtrack()
    of opBackref:
      let n = backrefMatchLen(caps, ins.arg1, input, pos)
      if n >= 0:
        inc pc; pos += n; seen = newSeq[bool](nInstr)
      else:
        backtrack()
    of opMatch:
      return MatchResult(matched: true, start: startPos, stop: pos,
                         captures: caps)
    else:
      # Epsilon ops: guard against zero-width cycles on this path.
      if seen[pc]:
        backtrack()
      else:
        seen[pc] = true
        case ins.op
        of opJmp:
          pc = ins.arg1
        of opSplit:
          stack.add(BacktrackEntry(kind: btAlt, pc: ins.arg2, pos: pos,
                                   caps: caps, seen: seen))
          pc = ins.arg1
        of opSplitLazy:
          stack.add(BacktrackEntry(kind: btAlt, pc: ins.arg1, pos: pos,
                                   caps: caps, seen: seen))
          pc = ins.arg2
        of opSave:
          if ins.arg1 >= 0 and ins.arg1 < caps.len:
            caps[ins.arg1] = pos
          inc pc
        of opProgress:
          inc pc
        of opAnchorStart:
          if anchorStartAt(input, pos, ins.neg): inc pc
          else: backtrack()
        of opAnchorEnd:
          if anchorEndAt(input, pos, inputLen, ins.neg): inc pc
          else: backtrack()
        of opWordBoundary:
          if wordBoundaryAt(input, pos, inputLen) != ins.neg: inc pc
          else: backtrack()
        of opLookahead, opLookbehind:
          if ins.arg1 >= 0 and ins.arg1 < prog.asserts.len:
            let (passed, r) = evalAssertion(prog, ins.arg1, ins.arg2,
                                            ins.neg,
                                            ins.op == opLookbehind,
                                            input, pos, caps)
            if passed:
              if r.matched:
                let n = min(caps.len, r.captures.len)
                for i in 0 ..< n:
                  if r.captures[i] >= 0: caps[i] = r.captures[i]
              inc pc
            else:
              backtrack()
          else:
            backtrack()
        of opAtomicBegin:
          stack.add(BacktrackEntry(kind: btCut))
          inc pc
        of opAtomicEnd:
          # Discard every alternative pushed since the matching begin.
          var found = false
          while stack.len > 0 and not found:
            let e = stack.pop()
            if e.kind == btCut: found = true
          inc pc
        else:
          backtrack()

#
# Main execution loop
#
proc exec(vm: var RegexVM, input: string, startPos: int): MatchResult {.inline.} =
  if vm.prog.hasAtomic or vm.prog.hasBackref:
    result = execBacktrackProg(vm.prog, input, startPos, 0, @[])
  elif vm.prog.numCaptures == 0 and not vm.prog.hasLazy:
    result = execFast(vm, input, startPos)
  else:
    result = execFull(vm, input, startPos)

proc execFrom(vm: var RegexVM, input: string, startPos, startPc: int): MatchResult {.inline.} =
  ## Execute NFA starting from a specific PC (for literal advance optimization).
  ## Only works for the fast path (no captures, no lazy).
  if vm.prog.hasAtomic or vm.prog.hasBackref:
    result = execBacktrackProg(vm.prog, input, startPos, startPc, @[])
  elif vm.prog.numCaptures == 0 and not vm.prog.hasLazy:
    # execFast variant that starts from startPc instead of pc=0
    let prog = addr vm.prog
    let inputLen = input.len
    clearPcSet(vm.pcCur)
    clearPcSet(vm.pcNxt)
    inc vm.gen
    addEpsilon(vm, vm.pcCur, startPc, startPos, inputLen, input)
    result = noMatch()
    var sp = startPos
    while true:
      inc vm.gen
      let ch = if sp < inputLen: input[sp] else: '\0'
      let atEnd = sp == inputLen
      clearPcSet(vm.pcNxt)
      for wordIdx in 0 ..< vm.pcCur.bits.len:
        var word = vm.pcCur.bits[wordIdx]
        while word != 0:
          let bit = countTrailingZeroBits(word)
          let pc = wordIdx * 64 + bit
          word = word and (word - 1)
          if pc >= prog.instrs.len: continue
          let ins = prog.instrs[pc]
          case ins.op
          of opMatch:
            if not result.matched or sp > result.stop:
              result = MatchResult(matched: true, start: startPos, stop: sp, captures: @[])
          of opChar:
            if not atEnd and ord(ch) == ins.arg1:
              addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
          of opAnyChar:
            if not atEnd and ch != '\n':
              addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
          of opAnyCharAll:
            if not atEnd:
              addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
          of opEscapeClass:
            if not atEnd and matchEscapeClass(char(ins.arg1), ch):
              addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
          of opCharClass:
            if not atEnd and matchCharClass(prog.classes[ins.arg1], ch):
              addEpsilon(vm, vm.pcNxt, pc + 1, sp + 1, inputLen, input)
          else: discard
      if atEnd: break
      if not anyPc(vm.pcNxt): break
      swap(vm.pcCur, vm.pcNxt)
      inc sp
  else:
    result = execFull(vm, input, startPos, startPc)

proc verifyAt(vm: var RegexVM, input: string, pos: int): MatchResult {.inline.} =
  ## Verify a single candidate start position with JIT native code when
  ## available, else with the NFA interpreter. Both recognize the same
  ## language (see the JIT parity suite), so candidate generation via the
  ## SIMD prefilter can be shared: positions are skipped with vector
  ## scans and only survivors run the verifier. Captures come from the
  ## JIT working buffer, mirroring interpreter capture slots (with -1
  ## for groups that did not participate).
  when not defined(noRegexJit):
    if vm.jit.fn != nil:
      let stopPos = jitcore.jitExec(vm.jit, input, pos)
      if stopPos >= 0:
        return MatchResult(matched: true, start: pos,
                           stop: stopPos, captures: jitcore.jitCaptures(vm.jit))
      return noMatch()
  vm.exec(input, pos)

proc execShape(pf: Prefilter, input: string,
               startPos, inputLen: int): MatchResult {.inline.} =
  var stop = -1

  case pf.shape
  of psAlphaWordStar:
    ## pfAlpha guarantees [a-zA-Z_] head, but re-check defensively.
    if startPos >= inputLen: return noMatch()
    if input[startPos] notin {'a'..'z', 'A'..'Z', '_'}: return noMatch()
    stop = scanNonWordChar(input, startPos + 1, inputLen)
    if stop < 0: stop = inputLen

  of psWordCharPlus:
    if startPos >= inputLen: return noMatch()
    stop = scanNonWordChar(input, startPos + 1, inputLen)
    if stop < 0: stop = inputLen

  of psWordCharStar:
    if startPos >= inputLen: return noMatch()
    stop = scanNonWordChar(input, startPos, inputLen)
    if stop < 0: stop = inputLen

  of psUpperDigitUnderPlus:
    ## head must be [A-Z_]  (pfUpperAlpha is a superset: [A-Z0-9_])
    if startPos >= inputLen: return noMatch()
    if input[startPos] notin {'A'..'Z', '_'}: return noMatch()
    if startPos + 1 >= inputLen: return noMatch()
    if input[startPos + 1] notin {'A'..'Z', '0'..'9', '_'}: return noMatch()
    stop = scanNonUpperDigitUnder(input, startPos + 2, inputLen)
    if stop < 0: stop = inputLen

  of psUpperDigitUnder2Plus:
    ## head must be [A-Z_] + ≥2 body chars
    if startPos >= inputLen: return noMatch()
    if input[startPos] notin {'A'..'Z', '_'}: return noMatch()
    if startPos + 2 >= inputLen: return noMatch()
    if input[startPos + 1] notin {'A'..'Z', '0'..'9', '_'}: return noMatch()
    if input[startPos + 2] notin {'A'..'Z', '0'..'9', '_'}: return noMatch()
    stop = scanNonUpperDigitUnder(input, startPos + 3, inputLen)
    if stop < 0: stop = inputLen

  of psUpperDigitUnderStar:
    if startPos >= inputLen: return noMatch()
    if input[startPos] notin {'A'..'Z', '_'}: return noMatch()
    stop = scanNonUpperDigitUnder(input, startPos + 1, inputLen)
    if stop < 0: stop = inputLen

  of psDigitPlus:
    if startPos >= inputLen: return noMatch()
    stop = startPos + 1
    while stop < inputLen and input[stop] in {'0'..'9'}: inc stop

  of psDigitStar:
    if startPos >= inputLen: return noMatch()
    stop = startPos
    while stop < inputLen and input[stop] in {'0'..'9'}: inc stop

  of psEndAnchorByte:
    ## X\s*$ — single byte + optional whitespace + anchor end
    ## The prefilter already found the byte; just check \s*$ from here.
    if startPos >= inputLen: return noMatch()
    # Skip whitespace after the byte
    var p = startPos + 1
    while p < inputLen and input[p] in {' ', '\t', '\n', '\r', '\f', '\v'}: inc p
    # Must be at end of input for $ anchor
    if p != inputLen: return noMatch()
    return MatchResult(matched: true, start: startPos, stop: inputLen, captures: @[])

  of psWordSpaceStarWord:
    ## \w+\s*\*+\s*\w+ — 5 SIMD phases, no NFA
    var p = startPos
    # Phase 1: \w+
    if p >= inputLen or input[p] notin {'a'..'z','A'..'Z','0'..'9','_'}:
      return noMatch()
    p = scanNonWordChar(input, p + 1, inputLen)
    if p < 0: p = inputLen
    # Phase 2: \s*
    while p < inputLen and input[p] in {' ', '\t', '\n', '\r', '\f', '\v'}: inc p
    # Phase 3: \*+
    if p >= inputLen or input[p] != '*': return noMatch()
    inc p
    while p < inputLen and input[p] == '*': inc p
    # Phase 4: \s*
    while p < inputLen and input[p] in {' ', '\t', '\n', '\r', '\f', '\v'}: inc p
    # Phase 5: \w+
    if p >= inputLen or input[p] notin {'a'..'z','A'..'Z','0'..'9','_'}:
      return noMatch()
    p = scanNonWordChar(input, p + 1, inputLen)
    if p < 0: p = inputLen
    return MatchResult(matched: true, start: startPos, stop: p, captures: @[])

  of psLitSpaceWordPlus:
    ## <literal>\s+\w+ — startPos is AFTER the literal prefix
    if startPos >= inputLen: return noMatch()
    var p = startPos
    # \s+: skip whitespace (at least 1)
    while p < inputLen and input[p] in {' ', '\t', '\n', '\r', '\f', '\v'}: inc p
    if p == startPos: return noMatch()
    # \w+: skip word chars (at least 1)
    if p >= inputLen or input[p] notin {'a'..'z','A'..'Z','0'..'9','_'}:
      return noMatch()
    p = scanNonWordChar(input, p + 1, inputLen)
    if p < 0: p = inputLen
    return MatchResult(matched: true, start: startPos, stop: p, captures: @[])

  of psHexPrefixHexPlus:
    ## 0[xX][0-9a-fA-F]+ — startPos is at '0'
    if startPos + 2 >= inputLen: return noMatch()
    if input[startPos] != '0': return noMatch()
    let xc = input[startPos + 1]
    if xc != 'x' and xc != 'X': return noMatch()
    var p = startPos + 2
    # [0-9a-fA-F]+: scan hex digits (at least 1)
    if p >= inputLen or input[p] notin {'0'..'9','a'..'f','A'..'F'}:
      return noMatch()
    inc p
    while p < inputLen and input[p] in {'0'..'9','a'..'f','A'..'F'}: inc p
    return MatchResult(matched: true, start: startPos, stop: p, captures: @[])

  of psLitWordSpaceWord:
    ## <literal>\s+[a-zA-Z_]\w* — startPos is AFTER the literal prefix
    if startPos >= inputLen: return noMatch()
    var p = startPos
    # \s+: skip whitespace (at least 1)
    while p < inputLen and input[p] in {' ', '\t', '\n', '\r', '\f', '\v'}: inc p
    if p == startPos: return noMatch()
    # [a-zA-Z_]: check head
    if p >= inputLen or input[p] notin {'a'..'z','A'..'Z','_'}: return noMatch()
    inc p
    # \w*: skip word chars
    p = scanNonWordChar(input, p, inputLen)
    if p < 0: p = inputLen
    return MatchResult(matched: true, start: startPos, stop: p, captures: @[])

  of psDigitPlusULSuffix:
    ## \d+[uUlL]* — startPos is at first digit
    if startPos >= inputLen or input[startPos] notin {'0'..'9'}:
      return noMatch()
    var p = startPos + 1
    # \d+: skip digits
    while p < inputLen and input[p] in {'0'..'9'}: inc p
    # [uUlL]*: skip suffix chars
    while p < inputLen and input[p] in {'u','U','l','L'}: inc p
    return MatchResult(matched: true, start: startPos, stop: p, captures: @[])

  of psLitWordSpaceWordPlus:
    ## <literal>\s+\w+\s+\w+ — startPos is AFTER the literal prefix
    if startPos >= inputLen: return noMatch()
    var p = startPos
    # \s+: skip whitespace (at least 1)
    while p < inputLen and input[p] in {' ', '\t', '\n', '\r', '\f', '\v'}: inc p
    if p == startPos: return noMatch()
    # \w+: skip word chars (at least 1)
    if p >= inputLen or input[p] notin {'a'..'z','A'..'Z','0'..'9','_'}:
      return noMatch()
    p = scanNonWordChar(input, p + 1, inputLen)
    if p < 0: p = inputLen
    # \s*: skip whitespace (optional)
    while p < inputLen and input[p] in {' ', '\t', '\n', '\r', '\f', '\v'}: inc p
    # \w+: skip word chars (at least 1)
    if p >= inputLen or input[p] notin {'a'..'z','A'..'Z','0'..'9','_'}:
      return noMatch()
    p = scanNonWordChar(input, p + 1, inputLen)
    if p < 0: p = inputLen
    return MatchResult(matched: true, start: startPos, stop: p, captures: @[])

  of psNone:
    return noMatch()

  if stop <= startPos: return noMatch()
  result = MatchResult(matched: true, start: startPos,
                       stop: stop, captures: @[])

#
# Public API
#

proc match*(vm: var RegexVM, input: string): MatchResult =
  ## Anchored full match: must start at 0 AND consume the whole string.
  when not defined(noRegexJit):
    if vm.jit.fn != nil:
      # Same compiled code as find(): the context flag makes opMatch
      # require end of input (with backtracking into alternatives).
      vm.jit.ctx.fullFlag = 1
      try:
        let stopPos = jitcore.jitExec(vm.jit, input, 0)
        if stopPos >= 0 and stopPos == input.len:
          return MatchResult(matched: true, start: 0, stop: stopPos,
                             captures: jitcore.jitCaptures(vm.jit))
        return noMatch()
      finally:
        vm.jit.ctx.fullFlag = 0
  result = vm.exec(input, 0)
  if result.matched and (result.start != 0 or result.stop != input.len):
    result = noMatch()

const InnerWordChars = {'a'..'z', 'A'..'Z', '0'..'9', '_'}
const InnerAlphaChars = {'a'..'z', 'A'..'Z', '_'}
const InnerSpaceChars = {' ', '\t', '\n', '\r', '\f', '\v'}

proc firstRunWindow(input: string, anchorPos, minPos, skipPairs: int,
                     gapFirst: bool): tuple[lo, hi: int] {.inline.} =
  ## Narrow the anchor's word/space region to the first pattern run:
  ## walk back trailing spaces, then `skipPairs` run+gap pairs (each
  ## pattern run but the first aligns one text run further back), then
  ## the first run itself. Any match using this anchor starts in
  ## [lo..hi] (or at the lo/r truncation edges the caller always tries).
  ## Sound only when no lone `*` run can shift the alignment — the
  ## caller falls back to the whole region otherwise. A leading gap
  ## extends lo back over spaces (gap-first prefixes may start there).
  var gp = anchorPos
  while gp > minPos and input[gp-1] in InnerSpaceChars: dec gp
  var k = skipPairs
  while k > 0:
    while gp > minPos and input[gp-1] in InnerWordChars: dec gp
    while gp > minPos and input[gp-1] in InnerSpaceChars: dec gp
    dec k
  let hi = gp
  while gp > minPos and input[gp-1] in InnerWordChars: dec gp
  var lo = gp
  if gapFirst:
    while lo > minPos and input[lo-1] in InnerSpaceChars: dec lo
  (max(lo, minPos), hi)

proc regionStart(input: string, anchorPos, minPos: int): int {.inline.} =
  ## Walk back over word/space chars to the start of the maximal region
  ## that could hold the inner-literal prefix. Any match using the anchor
  ## at anchorPos starts at or after the result: findInnerLiteral only
  ## walks prefixes that consume word/space characters.
  var s = anchorPos
  while s > minPos and input[s-1] in InnerWordChars + InnerSpaceChars: dec s
  s

template innerIsRunStart(input: string, p: int): bool =
  ## True when p starts a word run: used by the fastStarts path, where an
  ## exact-word loop opens the prefix, so any mid-run start implies its
  ## run start verifies and only run starts can be leftmost.
  input[p] in InnerWordChars and input[p-1] notin InnerWordChars

template innerPass(pf: Prefilter, input: string, p: int): bool =
  ## Candidate filter from the prefix's first atom. Gap-first prefixes
  ## may start anywhere (spaces included); alpha prefixes need an alpha
  ## start; otherwise any word char starts a candidate. The window
  ## endpoints are always tried (empty prefixes, region edges).
  pf.gapFirst or
    (if pf.firstAlpha: input[p] in InnerAlphaChars
     else: input[p] in InnerWordChars)

proc find*(vm: var RegexVM, input: string, startPos: int): MatchResult =
  ## Leftmost match at or after `startPos`, using SIMD prefilter/shape
  ## checks to skip positions and JIT native code (when compiled) to
  ## verify the survivors. Anchors still refer to the whole input:
  ## `^` matches only at offset 0 (or after '\n' with (?m)), never at
  ## `startPos` itself.
  let inputLen = input.len
  let pf = vm.prefilter
  var pos = max(startPos, 0)

  if pf.shape != psNone:
    while pos <= inputLen:
      # Candidate start for execShape. Inner-literal prefilters yield
      # anchor positions, so enumerate the word/space window before the
      # anchor and verify each candidate in leftmost order.
      var shapeStart = pos
      var anchorPos = -1
      if pf.kind == pfInnerLiteral:
        anchorPos = pf.nextCandidate(input, pos, inputLen)
        if anchorPos > inputLen: break
        let w = if pf.skipPairs: firstRunWindow(input, anchorPos, pos, max(pf.runGroups - 1, 0), pf.gapFirst)
                  else: (max(regionStart(input, anchorPos, pos), pos), anchorPos)
        let lo = w.lo
        let hi = w.hi
        var p = lo
        while p <= anchorPos:
          var okCand = p == lo or (p == anchorPos and pf.tryAnchorPos)
          if not okCand and p <= hi:
            okCand = if pf.fastStarts: innerIsRunStart(input, p) else: innerPass(pf, input, p)
          if okCand:
            let rc = execShape(pf, input, p, inputLen)
            if rc.matched and rc.stop > anchorPos:
              return rc
          inc p
        pos = anchorPos + 1
        continue
      else:
        pos = pf.nextCandidate(input, pos, inputLen)
        if pos > inputLen: break
        # For shapes with literal prefixes, execShape expects startPos AFTER the literal
        shapeStart = pos
        if pf.kind == pfLiteral and pf.literalEndPc > 0 and
           pf.shape in {psLitSpaceWordPlus, psLitWordSpaceWord, psLitWordSpaceWordPlus}:
          shapeStart = pos + pf.prefix.len
      let r = execShape(pf, input, shapeStart, inputLen)
      if r.matched and (anchorPos < 0 or r.stop > anchorPos):
        # For literal-prefix shapes, correct the start position
        if pf.kind == pfLiteral and pf.shape in {psLitSpaceWordPlus, psLitWordSpaceWord, psLitWordSpaceWordPlus}:
          return MatchResult(matched: true, start: pos, stop: r.stop, captures: r.captures)
        return r
      if anchorPos >= 0:
        pos = anchorPos + 1
      else:
        inc pos
    return noMatch()
  
  # Literal prefix with fixed offset — common for identifiers
  if pf.kind == pfLiteralAnchored:
    let plen  = pf.prefix.len
    let first = pf.prefix[0]
    var i     = pf.offset
    while i <= inputLen - plen:
      let r = scanByte(input, i, inputLen - plen + 1, first)
      if r < 0: break
      var hit = true
      for j in 1 ..< plen:
        if input[r + j] != pf.prefix[j]: hit = false; break
      if hit:
        let startA = max(0, r - pf.offset)
        if startA >= pos:
          let ra = vm.verifyAt(input, startA)
          if ra.matched: return ra
        let startB = max(0, r - pf.offset2)
        if startB >= pos and startB != max(0, r - pf.offset):
          let rb = vm.verifyAt(input, startB)
          if rb.matched: return rb
      i = r + 1
    return noMatch()

  # Inner literal with window enumeration: scan for the rare anchor,
  # then try every word/space-window position before it in leftmost
  # order. The window provably covers all possible match starts (the
  # walked prefix only consumes word/space characters).
  if pf.kind == pfInnerLiteral:
    var i = pos
    while i < inputLen:
      let r = scanByte(input, i, inputLen, pf.anchor)
      if r < 0: break
      let w = if pf.skipPairs: firstRunWindow(input, r, pos, max(pf.runGroups - 1, 0), pf.gapFirst)
                else: (max(regionStart(input, r, pos), pos), r)
      let lo = w.lo
      let hi = w.hi
      var p = lo
      while p <= r:
        var okCand = p == lo or (p == r and pf.tryAnchorPos)
        if not okCand and p <= hi:
          okCand = if pf.fastStarts: innerIsRunStart(input, p) else: innerPass(pf, input, p)
        if okCand:
          let ra = vm.verifyAt(input, p)
          if ra.matched and ra.stop > r:
            return ra
        inc p
      i = r + 1
    return noMatch()

  while pos <= inputLen:
    pos = pf.nextCandidate(input, pos, inputLen)
    if pos > inputLen: break
    let r = vm.verifyAt(input, pos)
    if r.matched: return r
    inc pos
  result = noMatch()

proc find*(vm: var RegexVM, input: string): MatchResult =
  ## Leftmost match anywhere in input. See `find(vm, input, startPos)`.
  vm.find(input, 0)

iterator matches*(vm: var RegexVM, input: string,
                  startPos: int): MatchResult =
  ## Yield all non-overlapping matches at or after `startPos`, using SIMD
  ## prefilter/shape checks to skip positions and JIT native code (when
  ## compiled) to verify the survivors. Anchors still refer to the whole
  ## input (see `find`). This is the body implementation; `findAll`
  ## collects it directly so the hot path stays a single inlined loop
  ## (nesting an iterator inside the public no-startPos wrapper turned
  ## the inner loop into a closure iterator and taxed every match).
  let inputLen = input.len
  let pf = vm.prefilter
  var pos = max(startPos, 0)

  if pf.shape != psNone:
    while pos <= inputLen:
      # Candidate start for execShape. Inner-literal prefilters yield
      # anchor positions, so enumerate the word/space window before the
      # anchor and verify each candidate in leftmost order.
      var shapeStart = pos
      var anchorPos = -1
      if pf.kind == pfInnerLiteral:
        anchorPos = pf.nextCandidate(input, pos, inputLen)
        if anchorPos > inputLen: break
        let w = if pf.skipPairs: firstRunWindow(input, anchorPos, pos, max(pf.runGroups - 1, 0), pf.gapFirst)
                  else: (max(regionStart(input, anchorPos, pos), pos), anchorPos)
        let lo = w.lo
        let hi = w.hi
        var p = lo
        var hit = false
        while p <= anchorPos:
          var okCand = p == lo or (p == anchorPos and pf.tryAnchorPos)
          if not okCand and p <= hi:
            okCand = if pf.fastStarts: innerIsRunStart(input, p) else: innerPass(pf, input, p)
          if okCand:
            let rc = execShape(pf, input, p, inputLen)
            if rc.matched and rc.stop > anchorPos:
              yield rc
              pos = advanceAfterMatch(rc.start, rc.stop)
              hit = true
              break
          inc p
        if not hit:
          pos = anchorPos + 1
        continue
      else:
        pos = pf.nextCandidate(input, pos, inputLen)
        if pos > inputLen: break
        # For shapes with literal prefixes, execShape expects startPos AFTER the literal
        shapeStart = pos
        if pf.kind == pfLiteral and pf.literalEndPc > 0 and
           pf.shape in {psLitSpaceWordPlus, psLitWordSpaceWord, psLitWordSpaceWordPlus}:
          shapeStart = pos + pf.prefix.len
      let r = execShape(pf, input, shapeStart, inputLen)
      if r.matched and (anchorPos < 0 or r.stop > anchorPos):
        # For literal-prefix shapes, correct the start position
        let m = if pf.kind == pfLiteral and pf.shape in {psLitSpaceWordPlus, psLitWordSpaceWord, psLitWordSpaceWordPlus}:
                  MatchResult(matched: true, start: pos, stop: r.stop, captures: r.captures)
                else:
                  r
        yield m
        pos = advanceAfterMatch(m.start, m.stop)
      elif anchorPos >= 0:
        pos = anchorPos + 1
      else:
        inc pos
  
  # Literal prefix with fixed offset — common for identifiers
  elif pf.kind == pfLiteralAnchored:
    let plen  = pf.prefix.len
    let first = pf.prefix[0]
    var i     = pf.offset
    while i <= inputLen - plen:
      let r = scanByte(input, i, inputLen - plen + 1, first)
      if r < 0: break
      var hit = true
      for j in 1 ..< plen:
        if input[r + j] != pf.prefix[j]: hit = false; break
      if hit:
        let startA = max(0, r - pf.offset)
        if startA >= pos:
          let ra = vm.verifyAt(input, startA)
          if ra.matched:
            yield ra
            pos = advanceAfterMatch(ra.start, ra.stop)
            i = r + 1
            continue
        let startB = max(0, r - pf.offset2)
        if startB >= pos and startB != max(0, r - pf.offset):
          let rb = vm.verifyAt(input, startB)
          if rb.matched:
            yield rb
            pos = advanceAfterMatch(rb.start, rb.stop)
            i = r + 1
            continue
      i = r + 1
  
  # Inner literal with window enumeration: scan for the rare anchor,
  # then try every word/space-window position before it in leftmost
  # order. The window provably covers all possible match starts (the
  # walked prefix only consumes word/space characters).
  elif pf.kind == pfInnerLiteral:
    var i = pos
    while i < inputLen:
      let r = scanByte(input, i, inputLen, pf.anchor)
      if r < 0: break
      let w = if pf.skipPairs: firstRunWindow(input, r, pos, max(pf.runGroups - 1, 0), pf.gapFirst)
                else: (max(regionStart(input, r, pos), pos), r)
      let lo = w.lo
      let hi = w.hi
      var p = lo
      var hit = false
      while p <= r:
        var okCand = p == lo or (p == r and pf.tryAnchorPos)
        if not okCand and p <= hi:
          okCand = if pf.fastStarts: innerIsRunStart(input, p) else: innerPass(pf, input, p)
        if okCand:
          let ra = vm.verifyAt(input, p)
          if ra.matched and ra.stop > r:
            yield ra
            pos = advanceAfterMatch(ra.start, ra.stop)
            i = pos
            hit = true
            break
        inc p
      if not hit:
        i = r + 1

  else:
    while pos <= inputLen:
      pos = pf.nextCandidate(input, pos, inputLen)
      if pos > inputLen: break
      if pf.kind == pfLiteral and pf.literalEndPc > 0:
        # Literal advance: verify prefix, then run the verifier after it.
        # The NFA can start mid-program (execFrom); JIT native code always
        # starts at pc 0, so it re-verifies the (cheap, SIMD-prefetched)
        # literal as part of the match.
        let plen = pf.prefix.len
        if pos + plen <= inputLen:
          var hit = true
          for j in 0 ..< plen:
            if input[pos + j] != pf.prefix[j]: hit = false; break
          if hit:
            when not defined(noRegexJit):
              if vm.jit.fn != nil:
                let r = vm.verifyAt(input, pos)
                if r.matched:
                  # Correct the start position to include the literal prefix
                  yield MatchResult(matched: true, start: pos,
                                    stop: r.stop, captures: r.captures)
                  pos = advanceAfterMatch(pos, r.stop)
                else:
                  inc pos
                continue
            let r = vm.execFrom(input, pos + plen, pf.literalEndPc)
            if r.matched:
              # Correct the start position to include the literal prefix
              yield MatchResult(matched: true, start: pos,
                                stop: r.stop, captures: r.captures)
              pos = advanceAfterMatch(pos, r.stop)
              continue
        inc pos
      else:
        let r = vm.verifyAt(input, pos)
        if r.matched:
          yield r
          pos = advanceAfterMatch(r.start, r.stop)
        else:
          inc pos

iterator matches*(vm: var RegexVM, input: string): MatchResult =
  ## Yield all non-overlapping matches in input. `findAll` collects the
  ## startPos iterator directly; this wrapper exists for call-site
  ## symmetry with `find(vm, input)`.
  for m in matches(vm, input, 0):
    yield m

proc findAll*(vm: var RegexVM, input: string,
              startPos: int): seq[MatchResult] =
  ## Find all non-overlapping matches at or after `startPos`.
  toSeq(vm.matches(input, startPos))

proc findAll*(vm: var RegexVM, input: string): seq[MatchResult] =
  ## Find all non-overlapping matches in input. Collects `matches`.
  toSeq(vm.matches(input, 0))

proc groupCount*(m: MatchResult): int {.inline.} =
  ## Number of capture groups (not counting the whole match at idx 0).
  m.captures.len div 2

proc group*(m: MatchResult, idx: int): CaptureGroup =
  result.index   = idx
  result.matched = false   ## explicit default — never rely on zero-init
  if idx == 0:
    result.start   = m.start
    result.stop    = m.stop
    result.matched = m.matched
    return
  if idx < 1: return       ## negative index → unmatched
  let slot = (idx - 1) * 2
  if m.captures.len == 0: return          ## no captures at all
  if slot + 1 >= m.captures.len: return   ## idx beyond allocated groups
  let lo = m.captures[slot]
  let hi = m.captures[slot + 1]
  if lo < 0 or hi < 0 or hi < lo: return  ## optional group did not participate
  result.start   = lo
  result.stop    = hi
  result.matched = true

proc str*(g: CaptureGroup, input: string): string {.inline.} =
  ## Extract the substring for a CaptureGroup.
  if not g.matched: return ""
  input[g.start ..< g.stop]

proc groupStr*(m: MatchResult, input: string, idx: int): string =
  ## Convenience: extract capture group string directly.
  ## idx = 0 → whole match.
  m.group(idx).str(input)

proc groups*(m: MatchResult, input: string): seq[string] =
  ## All capture groups as strings, index 1..n.
  ## An unmatched optional group is returned as "".
  let n = groupCount(m)
  result = newSeq[string](n)
  for i in 1 .. n:
    result[i - 1] = m.group(i).str(input)

proc allGroups*(m: MatchResult, input: string): seq[CaptureGroup] =
  ## All groups including whole match at [0].
  let n = groupCount(m)
  result = newSeq[CaptureGroup](n + 1)
  for i in 0 .. n:
    result[i] = m.group(i)

iterator eachGroup*(m: MatchResult, input: string): (int, string) =
  ## Yields (index, text) for every capture group 1..n.
  let n = groupCount(m)
  for i in 1 .. n:
    yield (i, m.group(i).str(input))

#
# String surgery: replace / split / isMatch
#

proc replacementError(msg: string): ref OpenParserRegexError =
  newException(OpenParserRegexError, msg)

proc resolveGroupRef(vm: RegexVM, m: MatchResult, input: string,
                     name: string): string =
  ## Resolve one template group reference (digits or a group name) to
  ## the matched text; unmatched optional groups expand to "".
  var idx: int
  if name.len > 0 and name[0] in {'0'..'9'}:
    for c in name:
      if c notin {'0'..'9'}:
        raise replacementError("Invalid group reference '$" & name &
          "' in replacement template")
    try:
      idx = parseInt(name)
    except ValueError:
      raise replacementError("Group reference '$" & name &
        "' out of range in replacement template")
  else:
    idx = vm.prog.groupName(name)
    if idx < 0:
      raise replacementError("Unknown group name '" & name &
        "' in replacement template")
  if idx > groupCount(m):
    raise replacementError("Group reference '$" & name &
      "' out of range in replacement template")
  m.groupStr(input, idx)

proc expandTemplate(vm: RegexVM, m: MatchResult, input: string,
                    repl: string): string =
  ## Expand a replacement template against one match. Syntax:
  ## `$$` literal '$'; `$0` whole match; `$1`..`$n` groups (all
  ## consecutive digits form the number); `${1}`, `${name}` braced
  ## forms; `\1` backslash digit form; `\\` literal backslash.
  result = newStringOfCap(repl.len + 16)
  var i = 0
  while i < repl.len:
    let c = repl[i]
    if c == '$':
      if i + 1 >= repl.len:
        raise replacementError("Trailing '$' in replacement template")
      let n = repl[i + 1]
      if n == '$':
        result.add('$'); i += 2
      elif n == '{':
        var j = i + 2
        while j < repl.len and repl[j] != '}': inc j
        if j >= repl.len:
          raise replacementError("Unterminated '${' in replacement template")
        result.add(resolveGroupRef(vm, m, input, repl[i + 2 ..< j]))
        i = j + 1
      elif n in {'0'..'9'}:
        var j = i + 1
        while j < repl.len and repl[j] in {'0'..'9'}: inc j
        result.add(resolveGroupRef(vm, m, input, repl[i + 1 ..< j]))
        i = j
      else:
        raise replacementError("Invalid '$" & n & "' in replacement template " &
          "(use '$$' for a literal '$')")
    elif c == '\\':
      if i + 1 < repl.len and repl[i + 1] == '\\':
        result.add('\\'); i += 2
      elif i + 1 < repl.len and repl[i + 1] in {'0'..'9'}:
        var j = i + 1
        while j < repl.len and repl[j] in {'0'..'9'}: inc j
        result.add(resolveGroupRef(vm, m, input, repl[i + 1 ..< j]))
        i = j
      else:
        result.add(c); inc i
    else:
      result.add(c); inc i

proc replace*(vm: var RegexVM, input: string, repl: string): string =
  ## Replace every non-overlapping match in `input` with the expanded
  ## template `repl` (see `expandTemplate` for `$1`/`${name}` syntax).
  ## Raises `OpenParserRegexError` on invalid template references.
  result = newStringOfCap(input.len + 16)
  var last = 0
  for m in vm.matches(input, 0):
    result.add(input[last ..< m.start])
    result.add(expandTemplate(vm, m, input, repl))
    last = m.stop
  result.add(input[last ..< input.len])

proc replace*(vm: var RegexVM, input: string, repl: Replacer): string =
  ## Replace every match with `repl(m, input)` for each match `m`.
  result = newStringOfCap(input.len + 16)
  var last = 0
  for m in vm.matches(input, 0):
    result.add(input[last ..< m.start])
    result.add(repl(m, input))
    last = m.stop
  result.add(input[last ..< input.len])

proc replaceFirst*(vm: var RegexVM, input: string, repl: string): string =
  ## Replace only the first match; input is returned unchanged when
  ## there is no match.
  let m = vm.find(input)
  if not m.matched: return input
  result = input[0 ..< m.start] & expandTemplate(vm, m, input, repl) &
           input[m.stop ..< input.len]

proc replaceFirst*(vm: var RegexVM, input: string, repl: Replacer): string =
  let m = vm.find(input)
  if not m.matched: return input
  result = input[0 ..< m.start] & repl(m, input) &
           input[m.stop ..< input.len]

proc split*(vm: var RegexVM, input: string, maxsplit: int = -1): seq[string] =
  ## Split `input` at every non-overlapping match; the pieces between
  ## matches are returned (leading/trailing empty pieces are kept).
  ## `maxsplit` < 0 means unlimited; otherwise at most that many splits.
  var last = 0
  var splits = 0
  for m in vm.matches(input, 0):
    if maxsplit >= 0 and splits >= maxsplit: break
    result.add(input[last ..< m.start])
    last = m.stop
    inc splits
  result.add(input[last ..< input.len])

proc isMatch*(vm: var RegexVM, input: string): bool =
  ## True when the pattern matches anywhere in `input`.
  vm.find(input).matched

proc fullMatch*(vm: var RegexVM, input: string): bool =
  ## True when the pattern matches the whole of `input` (same test as
  ## the `match` proc, without building a MatchResult).
  vm.match(input).matched

proc quoteMeta*(s: string): string =
  ## Escape regex metacharacters in `s` so the result is a pattern
  ## fragment matching `s` literally. Newlines/tabs/CRs are emitted as
  ## `\n`/`\t`/`\r` escapes; all other bytes pass through.
  result = newStringOfCap(s.len + 8)
  for c in s:
    case c
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    of '\t': result.add("\\t")
    of '\\', '.', '^', '$', '|', '?', '*', '+', '(', ')', '[', ']', '{', '}', '-', '#', ' ':
      result.add('\\'); result.add(c)
    else:
      result.add(c)

#
# Convenience one-liners
#
proc match*(pattern, input: string; opts: RegexOptions): MatchResult =
  var vm = initRegexVM(compile(pattern, opts))
  result = vm.match(input)
  vm.closeRegexVM()

proc match*(pattern, input: string): MatchResult =
  match(pattern, input, defaultRegexOptions())

proc find*(pattern, input: string; opts: RegexOptions): MatchResult =
  var vm = initRegexVM(compile(pattern, opts))
  result = vm.find(input)
  vm.closeRegexVM()

proc find*(pattern, input: string): MatchResult =
  find(pattern, input, defaultRegexOptions())

iterator matches*(pattern, input: string; opts: RegexOptions): MatchResult =
  ## Yield all non-overlapping matches of `pattern` in `input`.
  ## `findAll` collects this iterator.
  var vm = initRegexVM(compile(pattern, opts))
  for m in vm.matches(input, 0):
    yield m
  vm.closeRegexVM()

iterator matches*(pattern, input: string): MatchResult =
  for m in matches(pattern, input, defaultRegexOptions()):
    yield m

proc findAll*(pattern, input: string; opts: RegexOptions): seq[MatchResult] =
  toSeq(matches(pattern, input, opts))

proc findAll*(pattern, input: string): seq[MatchResult] =
  findAll(pattern, input, defaultRegexOptions())

proc replace*(pattern, input, repl: string; opts: RegexOptions): string =
  ## Replace every match of `pattern` in `input` (template `repl`).
  var vm = initRegexVM(compile(pattern, opts))
  result = vm.replace(input, repl)
  vm.closeRegexVM()

proc replaceAll*(pattern, input, repl: string): string =
  ## Replace every match of `pattern` in `input`. Named `replaceAll`
  ## (not `replace`) so bare calls stay unambiguous next to
  ## `strutils.replace`; the 4-arg `replace(..., opts)` form also exists.
  replace(pattern, input, repl, defaultRegexOptions())

proc replace*(pattern, input: string; repl: Replacer): string =
  var vm = initRegexVM(compile(pattern))
  result = vm.replace(input, repl)
  vm.closeRegexVM()

proc replaceFirst*(pattern, input, repl: string;
                   opts: RegexOptions): string =
  var vm = initRegexVM(compile(pattern, opts))
  result = vm.replaceFirst(input, repl)
  vm.closeRegexVM()

proc replaceFirst*(pattern, input, repl: string): string =
  replaceFirst(pattern, input, repl, defaultRegexOptions())

proc regexSplit*(pattern, input: string; opts: RegexOptions): seq[string] =
  ## Split `input` at every match of `pattern` (see `split` on RegexVM).
  var vm = initRegexVM(compile(pattern, opts))
  result = vm.split(input)
  vm.closeRegexVM()

proc regexSplit*(pattern, input: string): seq[string] =
  regexSplit(pattern, input, defaultRegexOptions())

proc isMatch*(pattern, input: string; opts: RegexOptions): bool =
  var vm = initRegexVM(compile(pattern, opts))
  result = vm.isMatch(input)
  vm.closeRegexVM()

proc isMatch*(pattern, input: string): bool =
  isMatch(pattern, input, defaultRegexOptions())

proc fullMatch*(pattern, input: string; opts: RegexOptions): bool =
  var vm = initRegexVM(compile(pattern, opts))
  result = vm.fullMatch(input)
  vm.closeRegexVM()

proc fullMatch*(pattern, input: string): bool =
  fullMatch(pattern, input, defaultRegexOptions())

