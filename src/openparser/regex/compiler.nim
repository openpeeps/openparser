# A collection of tiny parsers and dumpers
#
# (c) 2026 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/openparser

import std/[strutils, strformat]
import ./parser
import ./lexer

#
# Instruction set
#
type
  OpCode* = enum
    opChar          ## match exact character
    opAnyChar       ## match any character except '\n' (.)
    opAnyCharAll    ## match any character incl. '\n' ((?s).)
    opCharClass     ## match character class [abc] [^a-z]
    opEscapeClass   ## match \d \w \s \D \W \S
    opAnchorStart   ## assert position ^ 
    opAnchorEnd     ## assert position $
    opMatch         ## successful match
    opJmp           ## unconditional jump
    opSplit         ## fork execution (greedy: try t1 first, then t2)
    opSplitLazy     ## fork execution (lazy:   try t2 first, then t1)
    opSave          ## save current position into capture slot
    opProgress      ## guard against zero-width infinite loops
    opWordBoundary  ## assert word boundary: \b (neg=false) or \B (neg=true)
    opLookahead     ## zero-width assertion: sub-program in `asserts[arg1]`
                    ## must (neg=false) or must not (neg=true) match at the
                    ## current position; captures inside merge on success
    opLookbehind    ## like opLookahead, but the sub-program must end at
                    ## the current position; arg2 = its fixed byte width
    opAtomicBegin   ## cut point: alternatives pushed after this are
                    ## discarded when the matching opAtomicEnd passes
    opAtomicEnd     ## discard backtrack alternatives since the begin
    opBackref       ## match the exact text captured by group arg1
                    ## (1-based); fails if the group did not participate

  Instr* = object
    op*:     OpCode
    arg1*:   int          ## char ordinal / jump target / slot index
    arg2*:   int          ## second jump target (Split) / class index
    neg*:    bool         ## negate match (opCharClass / opEscapeClass);
                          ## on anchors: multiline assertion ((?m)^ / (?m)$)

  CompiledClass* = object
    ## Stored separately; instructions reference by index
    negated*: bool
    caseInsensitive*: bool  ## (?i): bitmap includes both letter cases
    items*:   seq[CharClassItem]
    bitmap*:  array[32, uint8]  ## 256-bit lookup: bitmap[byte shr 3] and (1u8 shl (byte and 7))

  PatternShape* = enum
    psNone
    psAlphaWordStar         ## [a-zA-Z_]\w*
    psWordCharPlus          ## \w+
    psWordCharStar          ## \w*
    psUpperDigitUnderPlus   ## [A-Z_][A-Z0-9_]+   (min total = 2)
    psUpperDigitUnderStar   ## [A-Z_][A-Z0-9_]*   (min total = 1)
    psUpperDigitUnder2Plus  ## [A-Z_][A-Z0-9_]{2,} (min total = 3)
    psDigitPlus             ## \d+
    psDigitStar             ## \d*
    psEndAnchorByte         ## X\s*$  (single byte + optional whitespace + anchor end)
    psWordSpaceStarWord     ## \w+\s*\*+\s*\w+
    psLitSpaceWordPlus      ## <literal>\s+\w+
    psHexPrefixHexPlus      ## 0[xX][0-9a-fA-F]+
    psLitWordSpaceWord      ## <literal>\s+[a-zA-Z_]\w*
    psDigitPlusULSuffix     ## \d+[uUlL]*
    psLitWordSpaceWordPlus  ## <literal>\w+\s+\w+

  AssertTestKind* = enum
    atChar     ## literal byte (arg1)
    atClass    ## character class (cls copy, bitmap precomputed)
    atEscape   ## escape class \d\D\w\W\s\S (arg1 as char)
    atAny      ## dot, not \n
    atAnyAll   ## dot with (?s)

  AssertTest* = object
    kind*: AssertTestKind
    arg1*: int            ## atChar: byte; atEscape: ord(char)
    cls*: CompiledClass   ## atClass only

  Program* = object
    instrs*:  seq[Instr]
    classes*: seq[CompiledClass]
    numCaptures*: int      ## total capture slots (each group uses 2: open/close)
    shape*:       PatternShape   ## set by compiler from AST
    hasLazy*:     bool
    specialFlags*: bool ## AST uses (?i)/(?m)/(?s) somewhere semantics-
                        ## relevant: shape fast paths and the prefilter
                        ## (both byte-exact) are disabled, JIT falls back
                        ## for multiline-anchor instructions
    groupNames*: seq[string] ## capture group names by index-1; "" for
                             ## unnamed groups. Use `groupName` to look up.
    asserts*: seq[Program]   ## lookahead sub-programs, referenced by
                             ## index from opLookahead instructions;
                             ## compiled with the same capture-slot layout
                             ## as the enclosing program so captures merge
    assertInfo*: seq[seq[AssertTest]] ## parallel to `asserts`: when the
                             ## body is a linear run of single-byte
                             ## consuming ops (no saves/splits/anchors),
                             ## the byte tests it consists of, in order.
                             ## Empty means the body needs the sub-VM.
                             ## Enables inline evaluation in the VM and
                             ## native emission in the JIT.
    hasAtomic*: bool         ## program uses (?>...) or possessive
                             ## quantifiers: runs on the backtracking
                             ## interpreter, shapes/prefilter off
    hasBackref*: bool        ## program uses \1../(?P=name): likewise
                             ## backtracking-only (Pike VM cannot)

  Regex* = Program

  RegexCompiler* = object
    prog: Program

  SkipLoopKind* = enum
    slkNone,       ## not a skipable loop
    slkByte,       ## stop on specific byte: [^X]*
    slkChar,       ## consume while byte equals: a* a+ (JIT only)
    slkNonWord,    ## stop on first non-\w: \w* \w+
    slkNonDigit,   ## stop on first non-\d: \d* \d+
    slkNonSpace,   ## stop on first non-\s: \s* \s+
    slkNonUpperDigitUnder,  ## stop on first non-[A-Z0-9_]

  SkipLoop* = tuple[kind: SkipLoopKind, stopCh: char, exit: int, ok: bool]

#
# Skip-loop analysis (shared by the interpreter fast path and the JIT).
# Recognizes simple greedy loops whose iterations can be replaced by a
# single scan to the run end:
#   [^X]*  → split(pc-2, exit); charclass at pc; jmp(split) at pc+1
#   \w+    → split(pc-3, exit); progress at pc-1; escapeClass at pc; jmp(split) at pc+1
#   \w*    → split(pc-2, exit); escapeClass at pc; jmp(split) at pc+1
#

proc skipLoopInfo*(prog: Program, pc: int): SkipLoop =
  ## Given a consuming PC parked in the PcSet (interpreter) or heading a
  ## loop body (JIT), look backwards to see if it's the body of a simple
  ## greedy loop. Returns the loop kind and the exit pc when the pattern
  ## matches.
  result.kind = slkNone
  result.ok   = false
  if pc < 0 or pc >= prog.instrs.len: return
  let cur = prog.instrs[pc]

  # --- Pattern A: [^X]*  ---  split; charclass; jmp(split)
  # The charClass body is at pc. split is at pc-1 or earlier, jmp at pc+1.
  if cur.op == opCharClass and pc + 1 < prog.instrs.len:
    let back = prog.instrs[pc + 1]
    if back.op == opJmp and back.arg1 >= 0 and back.arg1 < prog.instrs.len:
      let splitPc = back.arg1
      let splitIns = prog.instrs[splitPc]
      if splitIns.op == opSplit and splitIns.arg1 == pc and splitPc + 1 == pc:
        let exit = splitIns.arg2
        let cls = prog.classes[cur.arg1]
        if cls.negated and cls.items.len == 1:
          let item = cls.items[0]
          if not item.isRange and not item.isEscape:
            result.kind   = slkByte
            result.stopCh = item.ch
            result.exit   = exit
            result.ok     = true
            return

  # --- Pattern B: \w+ / \d+ / \s+  ---  split; progress; escapeClass; jmp(split)
  # escapeClass body is at pc. split is at pc-2, progress at pc-1, jmp at pc+1.
  if cur.op == opEscapeClass and pc >= 2 and pc + 1 < prog.instrs.len:
    let prev = prog.instrs[pc - 1]
    let back = prog.instrs[pc + 1]
    if prev.op == opProgress and back.op == opJmp and back.arg1 >= 0:
      let splitPc = back.arg1
      let splitIns = prog.instrs[splitPc]
      if splitIns.op == opSplit and splitIns.arg1 == pc - 1:
        let exit = splitIns.arg2
        case char(cur.arg1)
        of 'w': result.kind = slkNonWord
        of 'd': result.kind = slkNonDigit
        of 's': result.kind = slkNonSpace
        else: return
        result.exit = exit
        result.ok   = true
        return

  # --- Pattern C: \w* / \d* / \s*  ---  split; escapeClass; jmp(split)
  # escapeClass body is at pc. split is at pc-1, jmp at pc+1.
  if cur.op == opEscapeClass and pc >= 1 and pc + 1 < prog.instrs.len:
    let back = prog.instrs[pc + 1]
    if back.op == opJmp and back.arg1 >= 0:
      let splitPc = back.arg1
      let splitIns = prog.instrs[splitPc]
      if splitIns.op == opSplit and splitIns.arg1 == pc:
        let exit = splitIns.arg2
        case char(cur.arg1)
        of 'w': result.kind = slkNonWord
        of 'd': result.kind = slkNonDigit
        of 's': result.kind = slkNonSpace
        else: return
        result.exit = exit
        result.ok   = true
        return

proc skipLoopIsSafe*(prog: Program, loop: SkipLoop): bool =
  ## The SIMD jump is sound (interpreter) when the loop's exit successor
  ## can handle the character at the jump position — epsilon transitions
  ## are always safe (the NFA follows them), and consuming instructions
  ## are safe only if they match the stop character.
  let exit = loop.exit
  if exit < 0 or exit >= prog.instrs.len: return false
  let exitIns = prog.instrs[exit]
  case exitIns.op
  of opChar:
    # Only safe for byte-stop loops where the char matches
    if loop.kind == slkByte:
      return exitIns.arg1 == ord(loop.stopCh)
    return false
  of opMatch, opAnchorEnd:
    return true
  of opSplit, opSplitLazy, opSave, opProgress, opJmp:
    # Epsilon transitions — NFA follows them, always safe
    return true
  else:
    return false

proc progCanBeEmpty*(prog: Program): bool =
  ## True when opMatch is reachable from pc 0 without consuming input.
  ## A nullable pattern can match empty at a skipped offset, so position
  ## skipping (prefilters, shape fast paths) is unsound for it: every
  ## position must be verified. Computed once per compilation; DFS over
  ## the instruction stream following epsilon edges only.
  if prog.instrs.len == 0: return false
  var visited = newSeq[bool](prog.instrs.len)
  var stack = @[0]
  while stack.len > 0:
    let pc = stack.pop()
    if pc < 0 or pc >= prog.instrs.len or visited[pc]: continue
    visited[pc] = true
    case prog.instrs[pc].op
    of opMatch:
      return true
    of opJmp:
      stack.add(prog.instrs[pc].arg1)
    of opSplit, opSplitLazy:
      stack.add(prog.instrs[pc].arg1)
      stack.add(prog.instrs[pc].arg2)
    of opSave, opProgress, opAnchorStart, opAnchorEnd, opWordBoundary,
       opLookahead, opLookbehind, opAtomicBegin, opAtomicEnd:
      stack.add(pc + 1)  # zero-width: no input consumed
    else:
      discard  # consuming op: this path needs input
  false

#
# Helpers
#

const MaxProgramInstrs* = 1_000_000
  ## Maximum compiled program size; guards against quantifier-expansion
  ## blowups (e.g. `(a{1000}){1000}`) exhausting memory at compile time.

proc emit(c: var RegexCompiler, instr: Instr): int {.inline, discardable.} =
  ## Append instruction, return its index.
  if c.prog.instrs.len >= MaxProgramInstrs:
    raise newException(OpenParserRegexError,
      "Compiled regex exceeds maximum program size (" &
      $MaxProgramInstrs & " instructions)")
  result = c.prog.instrs.len
  c.prog.instrs.add(instr)

proc here(c: RegexCompiler): int {.inline.} =
  c.prog.instrs.len

proc patch(c: var RegexCompiler, idx: int, target: int) {.inline.} =
  ## Back-patch a jump target.
  c.prog.instrs[idx].arg1 = target

proc patch2(c: var RegexCompiler, idx: int, target: int) {.inline.} =
  c.prog.instrs[idx].arg2 = target

proc setBitmapBit(bitmap: var array[32, uint8], b: byte) {.inline.} =
  bitmap[b shr 3] = bitmap[b shr 3] or (1u8 shl (b and 7))

proc buildClassBitmap*(cls: var CompiledClass) {.inline.} =
  ## Populate cls.bitmap from cls.items. Called once at compile time.
  for item in cls.items:
    if item.isEscape:
      case item.escapeChar
      of 'd':
        for c in '0'..'9': setBitmapBit(cls.bitmap, c.byte)
      of 'D':
        for c in char(0)..char(255):
          if c notin {'0'..'9'}: setBitmapBit(cls.bitmap, c.byte)
      of 'w':
        for c in {'a'..'z','A'..'Z','0'..'9','_'}: setBitmapBit(cls.bitmap, c.byte)
      of 'W':
        for c in char(0)..char(255):
          if c notin {'a'..'z','A'..'Z','0'..'9','_'}: setBitmapBit(cls.bitmap, c.byte)
      of 's':
        for c in {' ','\t','\n','\r','\f','\v'}: setBitmapBit(cls.bitmap, c.byte)
      of 'S':
        for c in char(0)..char(255):
          if c notin {' ','\t','\n','\r','\f','\v'}: setBitmapBit(cls.bitmap, c.byte)
      else: discard
    elif item.isRange:
      for ci in ord(item.lo)..ord(item.hi):
        setBitmapBit(cls.bitmap, byte(ci))
    else:
      setBitmapBit(cls.bitmap, item.ch.byte)
  if cls.caseInsensitive:
    # Fold ASCII letters: every set letter gains its opposite case.
    # Done on the positive bitmap, before any negation is applied.
    for c in 'a'..'z':
      let b = byte(c)
      if (cls.bitmap[b shr 3] and (1u8 shl (b and 7))) != 0:
        setBitmapBit(cls.bitmap, byte(ord(c) - 32))
    for c in 'A'..'Z':
      let b = byte(c)
      if (cls.bitmap[b shr 3] and (1u8 shl (b and 7))) != 0:
        setBitmapBit(cls.bitmap, byte(ord(c) + 32))

proc addClass(c: var RegexCompiler, cls: CompiledClass): int {.inline.} =
  result = c.prog.classes.len
  var built = cls
  buildClassBitmap(built)
  c.prog.classes.add(built)

proc hasLazyNode(n: RegexNode): bool =
  case n.kind
  of rnQuantifier:
    if n.lazy: return true
    return hasLazyNode(n.operand)
  of rnConcat, rnAlternation:
    for c in n.children:
      if hasLazyNode(c): return true
  of rnGroup:
    return hasLazyNode(n.child)
  of rnLookahead:
    return hasLazyNode(n.body)
  else: discard
  false

#
# Core compiler  (AST → instruction stream)
#
proc compileNode(c: var RegexCompiler, n: RegexNode)
proc astHasSpecialFlags(n: RegexNode): bool
proc astHasAtomic(n: RegexNode): bool
proc astHasBackref(n: RegexNode): bool

proc compileQuantifier(c: var RegexCompiler, n: RegexNode) =
  let minRep = n.min
  let maxRep = n.max
  let lazy   = n.lazy
  if n.possessive:
    # Possessive quantifier = atomic quantifier: wrap the whole
    # expansion in a cut region.
    c.emit(Instr(op: opAtomicBegin))

  for _ in 0 ..< minRep:
    compileNode(c, n.operand)

  if maxRep == -1:
    if minRep == 0:
      # pure *  → split(body, exit); body; jmp(split)
      let splitPos = c.here()
      let splitIdx = c.emit(Instr(op: if lazy: opSplitLazy else: opSplit,
                                   arg1: splitPos + 1, arg2: -1))
      compileNode(c, n.operand)
      c.emit(Instr(op: opJmp, arg1: splitPos))
      patch2(c, splitIdx, c.here())   # arg2 = exit
    else:
      # + tail → split(body, exit); progress; body; jmp(split)
      # Split comes FIRST so the loop-back target is the split itself,
      # not progress. This prevents the visited-guard from blocking
      # re-entry via the loop-back jmp.
      let splitPos = c.here()
      let splitIdx = c.emit(Instr(op: if lazy: opSplitLazy else: opSplit,
                                   arg1: splitPos + 1, arg2: -1))
      c.emit(Instr(op: opProgress))
      compileNode(c, n.operand)
      c.emit(Instr(op: opJmp, arg1: splitPos))
      patch2(c, splitIdx, c.here())   # arg2 = exit (same for greedy & lazy)

  elif maxRep == minRep:
    discard   # already emitted exactly minRep copies

  else:
    # Bounded optional tail: (maxRep - minRep) optional copies.
    # arg1 always points to the body (instruction right after split).
    # arg2 always points to the shared exit position.
    # opSplit      → tries arg1 (body) first, arg2 (exit) second  → greedy
    # opSplitLazy  → tries arg2 (exit) first, arg1 (body) second  → lazy
    let extra = maxRep - minRep
    var splitIdxs: seq[int]
    for _ in 0 ..< extra:
      let splitPos = c.here()
      let si = c.emit(Instr(op: if lazy: opSplitLazy else: opSplit,
                             arg1: splitPos + 1, arg2: -1))
      splitIdxs.add(si)
      compileNode(c, n.operand)
    let exitPos = c.here()
    for si in splitIdxs:
      patch2(c, si, exitPos)   # arg2 = exit for both greedy and lazy

  if n.possessive:
    c.emit(Instr(op: opAtomicEnd))

const MaxLinearAssertTests = 1024
  ## Cap for linear-assert classification: the JIT emits one test per
  ## byte with immediates scaled by the byte offset (AArch64 add/sub
  ## immediates are 12-bit), and pathological fixed strings belong in
  ## the sub-VM anyway.

proc classifyLinearAssert(sub: Program): seq[AssertTest] =
  ## If `sub` is a linear run of single-byte consuming ops followed by
  ## opMatch (nothing else: no saves, splits, anchors, backrefs, or
  ## nested assertions), return its byte tests in order. The body
  ## then prefix-matches iff every test passes at consecutive input
  ## positions, and contains no captures to merge. Empty seq otherwise.
  result = @[]
  if sub.instrs.len < 2 or sub.instrs.len - 1 > MaxLinearAssertTests:
    return
  if sub.instrs[^1].op != opMatch:
    return
  for i in 0 ..< sub.instrs.len - 1:
    let ins = sub.instrs[i]
    case ins.op
    of opChar:
      result.add AssertTest(kind: atChar, arg1: ins.arg1)
    of opCharClass:
      if ins.arg1 < 0 or ins.arg1 >= sub.classes.len:
        return @[]
      result.add AssertTest(kind: atClass, cls: sub.classes[ins.arg1])
    of opEscapeClass:
      result.add AssertTest(kind: atEscape, arg1: ins.arg1)
    of opAnyChar:
      result.add AssertTest(kind: atAny)
    of opAnyCharAll:
      result.add AssertTest(kind: atAnyAll)
    else:
      return @[]

proc compileNode(c: var RegexCompiler, n: RegexNode) =
  case n.kind

  of rnChar:
    if n.rxFlags.caseInsensitive and n.ch in {'a'..'z', 'A'..'Z'}:
      # Case-folded literal: a one-char class whose bitmap carries both
      # cases (also keeps the byte-exact prefilter/shape paths out).
      let idx = c.addClass(CompiledClass(
        caseInsensitive: true,
        items: @[CharClassItem(isRange: false, ch: n.ch)]))
      c.emit(Instr(op: opCharClass, arg1: idx))
    else:
      c.emit(Instr(op: opChar, arg1: ord(n.ch)))

  of rnDot:
    c.emit(Instr(op: if n.rxFlags.dotAll: opAnyCharAll else: opAnyChar))

  of rnAnchorStart:
    c.emit(Instr(op: opAnchorStart, neg: n.rxFlags.multiLine))

  of rnAnchorEnd:
    c.emit(Instr(op: opAnchorEnd, neg: n.rxFlags.multiLine))

  of rnEscaped:
    ## \d \D \w \W \s \S  → escape class
    ## \b \B              → word boundary assertion
    ## anything else      → literal char
    case n.escape
    of 'd', 'D', 'w', 'W', 's', 'S':
      c.emit(Instr(op: opEscapeClass, arg1: ord(n.escape)))
    of 'b': c.emit(Instr(op: opWordBoundary))
    of 'B': c.emit(Instr(op: opWordBoundary, neg: true))
    of 'n': c.emit(Instr(op: opChar, arg1: ord('\n')))
    of 'r': c.emit(Instr(op: opChar, arg1: ord('\r')))
    of 't': c.emit(Instr(op: opChar, arg1: ord('\t')))
    of 'a': c.emit(Instr(op: opChar, arg1: ord('\a')))
    of 'e': c.emit(Instr(op: opChar, arg1: ord('\e')))
    of 'f': c.emit(Instr(op: opChar, arg1: ord('\f')))
    of 'v': c.emit(Instr(op: opChar, arg1: ord('\v')))
    else:
      c.emit(Instr(op: opChar, arg1: ord(n.escape)))

  of rnCharClass:
    let idx = c.addClass(CompiledClass(negated: n.negated,
      caseInsensitive: n.rxFlags.caseInsensitive, items: n.items))
    c.emit(Instr(op: opCharClass, arg1: idx, neg: n.negated))

  of rnConcat:
    for child in n.children:
      compileNode(c, child)

  of rnAlternation:
    ## A|B|C  →
    ##   split L_A, L_next
    ## L_A:  <A>; jmp L_end
    ## L_next: split L_B, L_next2
    ## L_B:  <B>; jmp L_end
    ##   ...
    ## L_end:
    var jmpIdxs: seq[int]
    for i, branch in n.children:
      if i < n.children.high:
        let si = c.emit(Instr(op: opSplit, arg1: c.here() + 1, arg2: -1))
        compileNode(c, branch)
        jmpIdxs.add(c.emit(Instr(op: opJmp, arg1: -1)))
        patch2(c, si, c.here())
      else:
        compileNode(c, branch)
    let endPos = c.here()
    for ji in jmpIdxs:
      patch(c, ji, endPos)

  of rnGroup:
    let openSlot  = n.index * 2
    let closeSlot = openSlot + 1
    if n.atomic:
      c.emit(Instr(op: opAtomicBegin))
    if n.capture:
      c.emit(Instr(op: opSave, arg1: openSlot))
    compileNode(c, n.child)
    if n.capture:
      c.emit(Instr(op: opSave, arg1: closeSlot))
    if n.atomic:
      c.emit(Instr(op: opAtomicEnd))
  of rnQuantifier:
    compileQuantifier(c, n)

  of rnLookahead:
    # Compile the assertion body as a sub-program with the same
    # capture-slot layout, and emit a zero-width opLookahead. The VM
    # runs the sub-program anchored at the current position.
    var sub = RegexCompiler()
    sub.prog.numCaptures = c.prog.numCaptures
    sub.prog.specialFlags = astHasSpecialFlags(n.body)
    sub.prog.hasAtomic = astHasAtomic(n.body)
    sub.prog.hasBackref = astHasBackref(n.body)
    sub.compileNode(n.body)
    sub.emit(Instr(op: opMatch))
    let idx = c.prog.asserts.len
    c.prog.asserts.add(sub.prog)
    var info = classifyLinearAssert(sub.prog)
    if n.behind:
      let w = lookbehindWidth(n.body)
      if not w.ok:
        raise newException(OpenParserRegexError,
          "Lookbehind body must have a fixed width")
      if w.width != info.len:
        info = @[]  # fixed-width but not a plain byte run (e.g. anchors)
      c.prog.assertInfo.add info
      c.emit(Instr(op: opLookbehind, arg1: idx, arg2: w.width,
                   neg: n.negative))
    else:
      c.prog.assertInfo.add info
      c.emit(Instr(op: opLookahead, arg1: idx, neg: n.negative))

  of rnBackref:
    c.emit(Instr(op: opBackref, arg1: n.refIndex))

  of rnEmpty:
    discard   # empty branch/group body emits no instructions

proc detectProgramShape(ast: RegexNode): PatternShape =
  ## Detect shape from the root AST node.
  ## Handles star (*), plus (+), and bounded-minimum ({n,}) quantifiers.

  ## Unwrap a single-node concat
  let root = if ast.kind == rnConcat and ast.children.len == 1:
               ast.children[0]
             else:
               ast

  proc isEscape(n: RegexNode, c: char): bool {.inline.} =
    n.kind == rnEscaped and n.escape == c

  proc isCharClassOf(n: RegexNode, ranges: seq[(char,char)],
                     singles: seq[char]): bool =
    if n.kind != rnCharClass or n.negated: return false
    var gotRanges: seq[(char,char)]
    var gotSingles: seq[char]
    for it in n.items:
      if it.isRange: gotRanges.add((it.lo, it.hi))
      else:          gotSingles.add(it.ch)
    if gotRanges.len != ranges.len or gotSingles.len != singles.len: return false
    for i in 0 ..< ranges.len:
      if gotRanges[i] != ranges[i]: return false
    for i in 0 ..< singles.len:
      if gotSingles[i] != singles[i]: return false
    true

  proc isQuantifier(n: RegexNode, exactMin: int, escapeChar: char): bool =
    ## Exact minimum match: execShape enforces only the minimums it
    ## implements (1 for `+` segments, 0 for `*`), so a quantifier like
    ## `\w{3,}` must not take a shape fast path built for `\w+`.
    n.kind == rnQuantifier and n.max == -1 and not n.lazy and
    n.min == exactMin and isEscape(n.operand, escapeChar)

  proc isLiteral(n: RegexNode, ch: char): bool =
    n.kind == rnChar and n.ch == ch

  ## \w+ / \w*  — single escape quantified
  if root.kind == rnQuantifier and root.max == -1 and not root.lazy:
    let body = root.operand
    if isEscape(body, 'w'):
      if root.min == 1: return psWordCharPlus
      if root.min == 0: return psWordCharStar
      return psNone # \w{2,} etc.: execShape has no minimum-length notion
    if isEscape(body, 'd'):
      if root.min == 1: return psDigitPlus
      if root.min == 0: return psDigitStar
      return psNone

  if root.kind != rnConcat: return psNone
  let kids = root.children
  let nkids = kids.len

  ## X\s*$ — single byte + optional \s + anchor end (3 children)
  if nkids == 3:
    if kids[0].kind == rnChar and
       kids[1].kind == rnQuantifier and kids[1].max == -1 and not kids[1].lazy and
       kids[1].min == 0 and isEscape(kids[1].operand, 's') and
       kids[2].kind == rnAnchorEnd:
      return psEndAnchorByte

  ## --- 2-child concat patterns ---
  if nkids == 2:
    let head = kids[0]
    let tail = kids[1]
    if tail.kind == rnQuantifier and tail.max == -1 and not tail.lazy:
      let body = tail.operand
      let minRep = tail.min

      ## [a-zA-Z_]\w*
      if isCharClassOf(head, @[('a','z'),('A','Z')], @['_']) and
         isEscape(body, 'w') and minRep == 0:
        return psAlphaWordStar

      ## [A-Z_][A-Z0-9_]{n,}
      if isCharClassOf(head, @[('A','Z')], @['_']) and
         isCharClassOf(body, @[('A','Z'),('0','9')], @['_']):
        case minRep
        of 0: return psUpperDigitUnderStar
        of 1: return psUpperDigitUnderPlus
        of 2: return psUpperDigitUnder2Plus
        else: discard # {3,} and up: no shape enforces that minimum

    ## \d+[uUlL]*  — head is \d+, tail is [uUlL]*
    if head.kind == rnQuantifier and head.max == -1 and not head.lazy and
       head.min == 1 and isEscape(head.operand, 'd'):
      if tail.kind == rnQuantifier and tail.max == -1 and not tail.lazy and tail.min == 0:
        let clsBody = tail.operand
        if clsBody.kind == rnCharClass and not clsBody.negated:
          var ulOk = true
          for it in clsBody.items:
            if it.isRange: ulOk = false; break
            elif it.ch notin {'u','U','l','L'}: ulOk = false; break
          if ulOk: return psDigitPlusULSuffix

  ## --- Multi-segment patterns (3+ children) ---

  ## \w+\s*\*+\s*\w+  — 5 children
  if nkids == 5:
    if kids[0].isQuantifier(1, 'w') and
       kids[1].isQuantifier(0, 's') and
       kids[2].kind == rnQuantifier and kids[2].max == -1 and not kids[2].lazy and
       kids[2].min == 1 and kids[2].operand.kind == rnEscaped and
       kids[2].operand.escape == '*' and
       kids[3].isQuantifier(0, 's') and
       kids[4].isQuantifier(1, 'w'):
      return psWordSpaceStarWord

  ## 0[xX][0-9a-fA-F]+  — 3 children: '0', [xX], [hex]+
  if nkids == 3:
    if kids[0].isLiteral('0') and
       kids[1].kind == rnCharClass and not kids[1].negated:
      var hasX = false
      for it in kids[1].items:
        if it.isRange and it.lo == 'x' and it.hi == 'X': hasX = true
        elif not it.isRange and (it.ch == 'x' or it.ch == 'X'): hasX = true
      if hasX and
         kids[2].kind == rnQuantifier and kids[2].max == -1 and not kids[2].lazy and
         kids[2].min == 1:
        let body = kids[2].operand
        if body.kind == rnCharClass and not body.negated:
          var hexOk = true
          for it in body.items:
            if it.isRange:
              if not ((it.lo >= '0' and it.hi <= '9') or
                      (it.lo >= 'a' and it.hi <= 'f') or
                      (it.lo >= 'A' and it.hi <= 'F')):
                hexOk = false; break
            elif it.ch notin {'0'..'9','a'..'f','A'..'F'}:
              hexOk = false; break
          if hexOk: return psHexPrefixHexPlus

  ## Find literal prefix length (consecutive rnChar children at start)
  var litEnd = 0
  while litEnd < nkids and kids[litEnd].kind == rnChar: inc litEnd

  ## <literal>\s+\w+  (e.g. #define\s+\w+)
  if litEnd >= 1 and litEnd + 2 == nkids:
    if kids[litEnd].isQuantifier(1, 's') and
       kids[litEnd + 1].isQuantifier(1, 'w'):
      return psLitSpaceWordPlus

  ## <literal>\w+\s+\w+  (e.g. typedef\s+\w+\s+\w+)
  if litEnd >= 1 and litEnd + 4 == nkids:
    if kids[litEnd].isQuantifier(1, 's') and
       kids[litEnd + 1].isQuantifier(1, 'w') and
       kids[litEnd + 2].isQuantifier(1, 's') and
       kids[litEnd + 3].isQuantifier(1, 'w'):
      return psLitWordSpaceWordPlus

  ## <literal>\s+[a-zA-Z_]\w*  (e.g. struct\s+[a-zA-Z_]\w*)
  ## Parser flattens [a-zA-Z_]\w* into 3 separate children: \s+, [a-zA-Z_], \w*
  if litEnd >= 1 and litEnd + 3 == nkids:
    if kids[litEnd].isQuantifier(1, 's') and
       kids[litEnd + 1].kind == rnCharClass and not kids[litEnd + 1].negated and
       isCharClassOf(kids[litEnd + 1], @[('a','z'),('A','Z')], @['_']) and
       kids[litEnd + 2].kind == rnQuantifier and kids[litEnd + 2].max == -1 and
       not kids[litEnd + 2].lazy and kids[litEnd + 2].min == 0 and
       isEscape(kids[litEnd + 2].operand, 'w'):
      return psLitWordSpaceWord

  psNone

#
# Public API
#

proc classHasLetter(items: seq[CharClassItem]): bool =
  for it in items:
    if it.isEscape: continue
    if it.isRange:
      if (it.lo in {'a'..'z', 'A'..'Z'}) or
         (it.hi in {'a'..'z', 'A'..'Z'}) or
         (it.lo <= 'z' and it.hi >= 'a') or
         (it.lo <= 'Z' and it.hi >= 'A'):
        return true
    elif it.ch in {'a'..'z', 'A'..'Z'}:
      return true
  false

proc astHasSpecialFlags(n: RegexNode): bool =
  ## True when some node carries flags that change its semantics:
  ## case-insensitive letter literals/classes, dotAll dots, multiline
  ## anchors. The byte-exact shape/prefilter fast paths are unsound for
  ## such programs, so `compile` disables them. (Extended mode is
  ## parse-time only and never appears here.)
  case n.kind
  of rnChar:
    n.rxFlags.caseInsensitive and n.ch in {'a'..'z', 'A'..'Z'}
  of rnCharClass:
    n.rxFlags.caseInsensitive and classHasLetter(n.items)
  of rnDot:
    n.rxFlags.dotAll
  of rnAnchorStart, rnAnchorEnd:
    n.rxFlags.multiLine
  of rnConcat, rnAlternation:
    for child in n.children:
      if astHasSpecialFlags(child): return true
    false
  of rnGroup:
    astHasSpecialFlags(n.child)
  of rnLookahead:
    astHasSpecialFlags(n.body)
  of rnQuantifier:
    astHasSpecialFlags(n.operand)
  else:
    false

proc collectGroupNames(n: RegexNode, names: var seq[string]) =
  case n.kind
  of rnGroup:
    if n.capture and n.index >= 0 and n.index < names.len:
      names[n.index] = n.groupName   # AST index is 0-based; group 1 = index 0
    collectGroupNames(n.child, names)
  of rnLookahead:
    collectGroupNames(n.body, names)
  of rnConcat, rnAlternation:
    for child in n.children:
      collectGroupNames(child, names)
  of rnQuantifier:
    collectGroupNames(n.operand, names)
  else:
    discard

proc groupName*(prog: Program, name: string): int =
  ## 1-based index of the capture group called `name`, or -1 if none.
  for i, n in prog.groupNames:
    if n.len > 0 and n == name: return i + 1
  -1

proc astHasAtomic(n: RegexNode): bool =
  ## True when the AST contains an atomic group or a possessive
  ## quantifier anywhere (including inside assertions).
  case n.kind
  of rnGroup:
    n.atomic or astHasAtomic(n.child)
  of rnQuantifier:
    n.possessive or astHasAtomic(n.operand)
  of rnLookahead:
    astHasAtomic(n.body)
  of rnConcat, rnAlternation:
    for child in n.children:
      if astHasAtomic(child): return true
    false
  else:
    false

proc astHasBackref(n: RegexNode): bool =
  case n.kind
  of rnBackref:
    true
  of rnGroup:
    astHasBackref(n.child)
  of rnQuantifier:
    astHasBackref(n.operand)
  of rnLookahead:
    astHasBackref(n.body)
  of rnConcat, rnAlternation:
    for child in n.children:
      if astHasBackref(child): return true
    false
  else:
    false

proc compile*(ast: RegexNode, numCaptures: int): Program =
  ## Compile from AST. numCaptures is needed to allocate capture slots, but
  ## is not stored in the Program itself (since it can be derived from the Save instructions)
  var c = RegexCompiler()
  c.prog.numCaptures = numCaptures
  c.prog.groupNames = newSeq[string](numCaptures)
  collectGroupNames(ast, c.prog.groupNames)
  c.prog.hasAtomic = astHasAtomic(ast)
  c.prog.hasBackref = astHasBackref(ast)
  c.prog.specialFlags = astHasSpecialFlags(ast) or c.prog.hasAtomic or
                        c.prog.hasBackref
  c.prog.shape       = if c.prog.specialFlags: psNone
                       else: detectProgramShape(ast)
  c.prog.hasLazy     = hasLazyNode(ast)
  c.compileNode(ast)
  c.emit(Instr(op: opMatch))
  result = c.prog

proc compile*(input: string; opts: RegexOptions): Program =
  ## Compile directly from pattern string with initial flags.
  var p = initRegexParser(input, opts)
  let ast = p.parse()
  result = compile(ast, p.captureCount)

proc compile*(input: string): Program =
  ## Convenience wrapper: compile directly from pattern string.
  compile(input, defaultRegexOptions())

proc re*(input: string): Program {.inline.} =
  ## Convenience wrapper: compile directly from pattern string.
  compile(input)

type
  CompileResult* = object
    ## Outcome of `tryCompile`: `ok` with a usable `prog`, or the
    ## regex error that compilation raised.
    ok*: bool
    prog*: Program
    error*: ref OpenParserRegexError

proc tryCompile*(input: string; opts: RegexOptions): CompileResult =
  ## Compile without raising: catches `OpenParserRegexError` and
  ## returns it in the result instead.
  try:
    result.prog = compile(input, opts)
    result.ok = true
  except OpenParserRegexError as e:
    result.ok = false
    result.error = e

proc tryCompile*(input: string): CompileResult =
  tryCompile(input, defaultRegexOptions())

#
# Disassembler
#
proc disassemble*(prog: Program): string =
  ## Disassemble instruction stream into human-readable form.
  var lines: seq[string]
  for i, ins in prog.instrs:
    let prefix = &"{i:04d}  "
    let s = case ins.op
      of opChar:
        let ch = char(ins.arg1)
        let repr = if ch in {' ' .. '~'}: &"'{ch}'" else: &"0x{ins.arg1:02x}"
        &"CHAR        {repr}"
      of opAnyChar:      "ANYCHAR"
      of opAnyCharAll:   "ANYCHAR_ALL"
      of opAnchorStart:
        if ins.neg: "ANCHOR_START_ML" else: "ANCHOR_START"
      of opAnchorEnd:
        if ins.neg: "ANCHOR_END_ML" else: "ANCHOR_END"
      of opEscapeClass:
        &"ESCAPE_CLASS  \\{char(ins.arg1)}"
      of opCharClass:
        let cls = prog.classes[ins.arg1]
        var desc = "["
        if cls.negated: desc.add('^')
        for it in cls.items:
          if it.isRange: desc.add(&"{it.lo}-{it.hi}")
          else:          desc.add($it.ch)
        desc.add(']')
        &"CHAR_CLASS  #{ins.arg1} {desc}"
      of opMatch:        "MATCH"
      of opJmp:          &"JMP         {ins.arg1:04d}"
      of opSplit:        &"SPLIT       {ins.arg1:04d}, {ins.arg2:04d}"
      of opSplitLazy:    &"SPLIT_LAZY  {ins.arg1:04d}, {ins.arg2:04d}"
      of opSave:         &"SAVE        slot[{ins.arg1}]"
      of opProgress:     "PROGRESS"
      of opWordBoundary:
        if ins.neg: "WORD_BOUNDARY \\B" else: "WORD_BOUNDARY \\b"
      of opLookahead:
        if ins.neg: "LOOKAHEAD_NEG #" & $ins.arg1 else: "LOOKAHEAD #" & $ins.arg1
      of opLookbehind:
        if ins.neg: "LOOKBEHIND_NEG #" & $ins.arg1 & " w=" & $ins.arg2
        else: "LOOKBEHIND #" & $ins.arg1 & " w=" & $ins.arg2
      of opAtomicBegin:   "ATOMIC_BEGIN"
      of opAtomicEnd:     "ATOMIC_END"
      of opBackref:       "BACKREF     \\" & $ins.arg1
    lines.add(prefix & s)
  result = lines.join("\n")

when isMainModule:
  const patterns = [
    r"a*",
    r"ab+",
    r"(cd|ef)?",
    r"[0-9]{2,4}",
    r"^hello.*world$",
    r"foo\.",
    r"a|b|c",
    r"\d+\s*\w",
  ]
  for pat in patterns:
    echo "=== " & pat & " ==="
    let prog = compile(pat)
    echo disassemble(prog)
    echo ""