# A collection of tiny parsers and dumpers
#
# (c) 2026 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/openparser

import std/strutils
import ./lexer

const MaxRepeatCount* = 100_000
  ## Maximum allowed repetition count in {n}, {n,} and {n,m}; guards
  ## against quantifier-expansion blowups at compile time.

type
  RegexOptions* = object
    ## Compile-time flags. Also settable inline with `(?i)`, `(?m)`,
    ## `(?s)`, `(?x)`, scoped forms `(?i:...)`, and negations `(?-i)`.
    caseInsensitive*: bool  ## 'i': fold case for literals and classes
    multiLine*: bool        ## 'm': ^/$ match at line boundaries
    dotAll*: bool           ## 's': '.' also matches '\n'
    extended*: bool         ## 'x': ignore whitespace and #-comments outside classes

  RegexNodeKind* = enum
    rnChar          # literal character: 'a'
    rnEscaped       # escape sequence: \d \w \s \D etc.
    rnDot           # any character: .
    rnAnchorStart   # ^
    rnAnchorEnd     # $
    rnConcat        # AB
    rnAlternation   # A|B
    rnGroup         # (A)
    rnCharClass     # [abc] [^a-z]
    rnQuantifier    # A{n,m}  A*  A+  A?
    rnEmpty         # empty branch/group body: a|  (|x)  ()
    rnLookahead     # (?=...) positive / (?!...) negative assertion
    rnBackref       # \1 .. \9 and (?P=name) backreference

  RegexQuantifierKind* = enum
    rqStar          # *  → {0, ∞}
    rqPlus          # +  → {1, ∞}
    rqQuestion      # ?  → {0, 1}
    rqRange         # {n,m}

  RegexNode* {.acyclic.} = ref object
    line*, col*, pos*: int
    rxFlags*: RegexOptions  ## flags in effect where this node was parsed
    case kind*: RegexNodeKind
    of rnChar:
      ch*: char
    of rnEscaped:
      escape*: char           # raw char after backslash
    of rnDot, rnAnchorStart, rnAnchorEnd, rnEmpty:
      discard
    of rnConcat, rnAlternation:
      children*: seq[RegexNode]
    of rnGroup:
      capture*: bool
      index*: int             # capture group index (0 = non-capturing)
      groupName*: string
      atomic*: bool           # (?>...) atomic group: no backtracking into it
      child*: RegexNode
    of rnCharClass:
      negated*: bool
      items*: seq[CharClassItem]
    of rnQuantifier:
      qkind*: RegexQuantifierKind
      min*: int
      max*: int               # -1 = infinity
      lazy*: bool
      possessive*: bool       # *+ ++ ?+ {n,m}+ : quantifier is atomic
      operand*: RegexNode
    of rnLookahead:
      negative*: bool         # true for (?!...) / (?<!...)
      behind*: bool           # true for lookbehind (?<=...) / (?<!...)
      body*: RegexNode
    of rnBackref:
      refName*: string        # group name for (?P=name), "" for \n
      refIndex*: int          # 1-based capture group index

  CharClassItem* {.acyclic.} = object
    case isRange*: bool
    of true:
      lo*, hi*: char
    of false:
      ch*: char
    isEscape*:  bool   ## true when item is \d \w \s \D \W \S
    escapeChar*: char  ## the escape letter, e.g. 's' for \s

  RegexParser* = object
    lexer*: RegexLexer
    current*: RegexToken
    prev*: RegexToken
    captureCount: int
    captureNames*: seq[string]  ## names of groups allocated so far,
                                ## for (?P=name) resolution
    flags*: RegexOptions    ## flags currently in effect (mutated by (?flags))
    inCharClass: bool       ## extended-mode skipping is off inside [...]

proc defaultRegexOptions*(): RegexOptions =
  ## All flags off: case-sensitive, single-line, '.' excludes '\n',
  ## whitespace in the pattern is literal.
  RegexOptions()

#
# Helpers
#

proc advanceRaw(p: var RegexParser) {.inline.} =
  p.prev = p.current
  p.current = p.lexer.getToken()

proc isSkippable(p: RegexParser): bool {.inline.} =
  ## Extended-mode ignorable token: whitespace or '#' outside classes.
  p.flags.extended and not p.inCharClass and p.current.kind == tkChar and
    p.current.lexeme.len == 1 and
    p.current.lexeme[0] in {' ', '\t', '\f', '\v', '#'}

proc skipIgnored(p: var RegexParser) =
  ## Drop ignorable tokens (extended mode). A '#' comment runs to the
  ## end of its physical line; the lexer silently consumes newlines, so
  ## the comment ends when the token line number changes.
  while p.isSkippable():
    if p.current.lexeme == "#":
      let line = p.current.line
      while p.current.kind != tkEof and p.current.line == line:
        p.advanceRaw()
    else:
      p.advanceRaw()

proc advance(p: var RegexParser) {.inline.} =
  p.advanceRaw()
  if p.flags.extended and not p.inCharClass:
    p.skipIgnored()

proc check(p: RegexParser, kind: RegexTokenKind): bool {.inline.} =
  p.current.kind == kind

proc eat(p: var RegexParser, kind: RegexTokenKind): RegexToken {.discardable.} =
  if p.current.kind != kind:
    p.lexer.error("Expected " & $kind & " but got " & $p.current.kind &
                  " '" & p.current.lexeme & "'")
  result = p.current
  p.advance()

proc atEnd(p: RegexParser): bool {.inline.} =
  p.current.kind in {tkEof, tkNewline}

proc node(kind: RegexNodeKind, tok: RegexToken, flags: RegexOptions): RegexNode {.inline.} =
  RegexNode(kind: kind, line: tok.line, col: tok.col, pos: tok.pos,
            rxFlags: flags)

#
# Forward declaration
#
proc parseAlternation(p: var RegexParser): RegexNode

#
# Character class  [abc]  [^a-z0-9]  — with nested classes and POSIX
# classes ([:alpha:], [:^digit:], ...). Nested/POSIX sets are flattened
# into CharClassItems; a negated nested class contributes the
# complement set (expanded to byte ranges), which composes correctly
# under an outer negation because the bitmap is built before negation.
#

proc markRange(s: var array[256, bool], lo, hi: int) =
  for b in lo .. hi:
    if b >= 0 and b < 256: s[b] = true

proc posixSet(name: string): array[256, bool] =
  ## Byte set for a POSIX class name (ASCII definitions).
  case name
  of "alnum":
    markRange(result, '0'.ord, '9'.ord)
    markRange(result, 'a'.ord, 'z'.ord)
    markRange(result, 'A'.ord, 'Z'.ord)
  of "alpha":
    markRange(result, 'a'.ord, 'z'.ord)
    markRange(result, 'A'.ord, 'Z'.ord)
  of "blank":
    result[' '.ord] = true
    result['\t'.ord] = true
  of "cntrl":
    markRange(result, 0, 31)
    result[127] = true
  of "digit":
    markRange(result, '0'.ord, '9'.ord)
  of "graph":
    markRange(result, 33, 126)
  of "lower":
    markRange(result, 'a'.ord, 'z'.ord)
  of "print":
    markRange(result, 32, 126)
  of "punct":
    markRange(result, 33, 47)
    markRange(result, 58, 64)
    markRange(result, 91, 96)
    markRange(result, 123, 126)
  of "space":
    markRange(result, 9, 13)
    result[32] = true
  of "upper":
    markRange(result, 'A'.ord, 'Z'.ord)
  of "word":
    markRange(result, '0'.ord, '9'.ord)
    markRange(result, 'a'.ord, 'z'.ord)
    markRange(result, 'A'.ord, 'Z'.ord)
    result['_'.ord] = true
  of "xdigit":
    markRange(result, '0'.ord, '9'.ord)
    markRange(result, 'a'.ord, 'f'.ord)
    markRange(result, 'A'.ord, 'F'.ord)
  else:
    discard

const PosixClassNames = ["alnum", "alpha", "blank", "cntrl", "digit",
  "graph", "lower", "print", "punct", "space", "upper", "word", "xdigit"]

proc itemsToSet(items: seq[CharClassItem]): array[256, bool] =
  for it in items:
    if it.isEscape:
      case it.escapeChar
      of 'd': markRange(result, '0'.ord, '9'.ord)
      of 'D':
        markRange(result, 0, 255)
        for b in '0'.ord .. '9'.ord: result[b] = false
      of 'w':
        markRange(result, '0'.ord, '9'.ord)
        markRange(result, 'a'.ord, 'z'.ord)
        markRange(result, 'A'.ord, 'Z'.ord)
        result['_'.ord] = true
      of 'W':
        markRange(result, 0, 255)
        markRange(result, '0'.ord, '9'.ord)
        markRange(result, 'a'.ord, 'z'.ord)
        markRange(result, 'A'.ord, 'Z'.ord)
        result['_'.ord] = false
      of 's':
        for b in [9, 10, 11, 12, 13, 32]: result[b] = true
      of 'S':
        markRange(result, 0, 255)
        for b in [9, 10, 11, 12, 13, 32]: result[b] = false
      else: discard
    elif it.isRange:
      markRange(result, it.lo.ord, it.hi.ord)
    else:
      result[it.ch.ord] = true

proc addSetItems(items: var seq[CharClassItem],
                 s: array[256, bool]) =
  ## Append a byte set as coalesced range/single items.
  var i = 0
  while i < 256:
    if not s[i]:
      inc i
      continue
    var j = i
    while j + 1 < 256 and s[j + 1]: inc j
    if j > i:
      items.add(CharClassItem(isRange: true, lo: char(i), hi: char(j)))
    else:
      items.add(CharClassItem(isRange: false, ch: char(i)))
    i = j + 1

proc tryParsePosixClass(p: var RegexParser,
                        cls: RegexNode): bool =
  ## Speculatively parse `[:name:]` / `[:^name:]` at the current '['.
  ## On any shape mismatch the parser state is restored and false is
  ## returned (the '[' is then a nested-class opener). A well-formed
  ## but unknown name is an error, matching PCRE.
  let savedLexer = p.lexer
  let savedCurrent = p.current
  let savedPrev = p.prev
  template restore() =
    p.lexer = savedLexer
    p.current = savedCurrent
    p.prev = savedPrev
  p.advance()   # consume '['; current must be ':'
  if not (p.current.kind == tkChar and p.current.lexeme == ":"):
    restore(); return false
  p.advance()
  var negated = false
  if p.current.kind == tkCaret:
    negated = true
    p.advance()
  var name = ""
  while p.current.kind == tkChar and p.current.lexeme.len == 1 and
        p.current.lexeme[0] in {'a'..'z', 'A'..'Z'}:
    name.add(p.current.lexeme[0])
    p.advance()
  if name.len == 0 or
     not (p.current.kind == tkChar and p.current.lexeme == ":"):
    restore(); return false
  p.advance()
  if p.current.kind != tkRBracket:
    restore(); return false
  if name notin PosixClassNames:
    p.lexer.error("Unknown POSIX character class '[:" & name & ":]'")
  p.advance()   # consume ']'
  var s = posixSet(name)
  if negated:
    for b in 0 .. 255: s[b] = not s[b]
  addSetItems(cls.items, s)
  true

proc parseCharClass(p: var RegexParser): RegexNode =
  let startTok = p.prev           # already consumed '['
  result = node(rnCharClass, startTok, p.flags)
  p.lexer.octalEscapes = true     # \1-\7 are octal inside [...], not backrefs

  if p.check(tkCaret):
    result.negated = true
    p.advance()

  var firstItem = true
  var segments: seq[seq[CharClassItem]] = @[]   # && intersection operands
  while not p.atEnd():
    # ']' as the very first class character (after optional '^') is a
    # literal, per PCRE: []] and [^]] contain ']'.
    if p.check(tkRBracket) and not firstItem:
      break
    if p.current.kind == tkChar and p.current.lexeme == "&" and
       (result.items.len > 0 or segments.len > 0):
      # Speculatively consume a second '&': '&&' is the PCRE class
      # intersection operator; a lone '&' stays a literal item.
      let savedLexer = p.lexer
      let savedCurrent = p.current
      let savedPrev = p.prev
      p.advance()
      if p.current.kind == tkChar and p.current.lexeme == "&":
        p.advance()
        segments.add(result.items)
        result.items = @[]
        firstItem = false
        continue
      p.lexer = savedLexer
      p.current = savedCurrent
      p.prev = savedPrev
    if p.current.kind == tkLBracket:
      # Nested class [...] or POSIX class [:name:]
      if p.tryParsePosixClass(result):
        firstItem = false
        continue
      p.inCharClass = true
      p.advance()   # consume inner '['
      let inner = p.parseCharClass()
      if inner.negated:
        var s = itemsToSet(inner.items)
        for b in 0 .. 255: s[b] = not s[b]
        addSetItems(result.items, s)
      else:
        for it in inner.items:
          result.items.add(it)
      p.inCharClass = true   # parseCharClass clears it at its ']'
      p.lexer.octalEscapes = true
      firstItem = false
      continue
    let loTok = p.current
    firstItem = false
    var loChar: char

    case loTok.kind
    of tkChar:
      # A decoded escape (\x.. etc.) may carry several bytes; all but the
      # last are plain singles, the last may still open a range.
      for i in 0 ..< loTok.lexeme.len - 1:
        result.items.add(CharClassItem(isRange: false, ch: loTok.lexeme[i]))
      loChar = loTok.lexeme[^1]
      p.advance()
    of tkNumber:
      # A number token may be multi-digit (e.g. "123" in [abc123]).
      # PCRE reads classes char by char, so all but the last digit are
      # plain singles; the last may still open a range below.
      for i in 0 ..< loTok.lexeme.len - 1:
        result.items.add(CharClassItem(isRange: false, ch: loTok.lexeme[i]))
      loChar = loTok.lexeme[^1]
      p.advance()
    of tkEscaped:
      let ec = loTok.lexeme[0]
      p.advance()
      if ec in {'1'..'9'}:
        p.lexer.error("Backreference \\" & ec &
          " is not supported inside a character class")
      # Class-escape sequences (\d \D \w \W \s \S) — store as isEscape item
      # and continue directly; they cannot form a range.
      if ec in {'d', 'D', 'w', 'W', 's', 'S'}:
        result.items.add(CharClassItem(isEscape: true, escapeChar: ec))
        continue
      # All other escapes resolve to a literal char; \b inside a class
      # is the backspace character, per PCRE.
      loChar = case ec
        of 'n': '\n'
        of 't': '\t'
        of 'r': '\r'
        of 'f': '\f'
        of 'v': '\v'
        of 'a': '\a'
        of 'e': '\e'
        of 'b': '\b'
        else:   ec
    of tkDot:
      loChar = '.'
      p.advance()
    else:
      loChar = loTok.lexeme[0]
      p.advance()

    if p.check(tkHyphen):
      p.advance()
      if p.check(tkRBracket):
        result.items.add(CharClassItem(isRange: false, ch: loChar))
        result.items.add(CharClassItem(isRange: false, ch: '-'))
      else:
        let hiTok = p.current
        var hiChar: char
        var hiRest = ""
        case hiTok.kind
        of tkChar:
          hiChar = hiTok.lexeme[0]
          if hiTok.lexeme.len > 1:
            hiRest = hiTok.lexeme[1 .. ^1]
          p.advance()
        of tkNumber:
          # Multi-digit hi side (e.g. "34" in [2-34]): the first char
          # closes the range, the rest are plain singles after it.
          hiChar = hiTok.lexeme[0]
          if hiTok.lexeme.len > 1:
            hiRest = hiTok.lexeme[1 .. ^1]
          p.advance()
        of tkEscaped:
          hiChar = case hiTok.lexeme[0]   # same fix for hi side of range
            of 'n': '\n'
            of 't': '\t'
            of 'r': '\r'
            of 'f': '\f'
            of 'v': '\v'
            of 'a': '\a'
            of 'e': '\e'
            of 'b': '\b'
            else:   hiTok.lexeme[0]
          p.advance()
        else:
          hiChar = hiTok.lexeme[0]
          p.advance()
        if loChar > hiChar:
          p.lexer.error("Character class range out of order: " &
                        $loChar & "-" & $hiChar)
        result.items.add(CharClassItem(isRange: true, lo: loChar, hi: hiChar))
        for c in hiRest:
          result.items.add(CharClassItem(isRange: false, ch: c))
    else:
      result.items.add(CharClassItem(isRange: false, ch: loChar))

  if segments.len > 0:
    # Intersect all && operands as byte sets (left-associative);
    # outer negation still applies afterwards via result.negated.
    segments.add(result.items)
    var s = itemsToSet(segments[0])
    for i in 1 ..< segments.len:
      let s2 = itemsToSet(segments[i])
      for b in 0 .. 255:
        s[b] = s[b] and s2[b]
    result.items = @[]
    addSetItems(result.items, s)

  p.inCharClass = false   # restore extended-mode skipping after ']'
  p.lexer.octalEscapes = false
  eat(p, tkRBracket)

#
# Quantifier suffix:  *  +  ?  {n}  {n,}  {n,m}
#
proc parseRepeatCount(p: var RegexParser, lexeme: string): int =
  ## Parse a {n,m} count, reporting overflow and over-cap values as
  ## regex errors instead of leaking ValueError/OverflowError.
  try:
    result = parseInt(lexeme)
  except ValueError:
    # parseInt raises ValueError both for malformed and out-of-range input
    p.lexer.error("Repetition count too large: " & lexeme)
  if result > MaxRepeatCount:
    p.lexer.error("Repetition count exceeds maximum (" &
      $MaxRepeatCount & "): " & lexeme)

proc parseQuantifier(p: var RegexParser, operand: RegexNode): RegexNode =
  let tok = p.current
  result = node(rnQuantifier, tok, p.flags)
  result.operand = operand

  case tok.kind
  of tkStar:
    p.advance()
    result.qkind = rqStar; result.min = 0; result.max = -1
  of tkPlus:
    p.advance()
    result.qkind = rqPlus; result.min = 1; result.max = -1
  of tkQuestion:
    p.advance()
    result.qkind = rqQuestion; result.min = 0; result.max = 1
  of tkLBrace:
    p.advance()
    result.qkind = rqRange
    let minTok = eat(p, tkNumber)
    result.min = parseRepeatCount(p, minTok.lexeme)
    if p.check(tkComma):
      p.advance()
      if p.check(tkNumber):
        result.max = parseRepeatCount(p, p.current.lexeme)
        p.advance()
      else:
        result.max = -1         # {n,} = n or more
    else:
      result.max = result.min   # {n} = exactly n
    eat(p, tkRBrace)
    if result.max >= 0 and result.max < result.min:
      p.lexer.error("Repetition range {" & $result.min & "," & $result.max &
        "} has minimum greater than maximum")
  else:
    return operand              # no quantifier – return operand unchanged

  # optional lazy modifier
  if p.check(tkQuestion):
    result.lazy = true
    p.advance()

  # possessive modifier: *+ ++ ?+ {n,m}+ (mutually exclusive with lazy)
  if not result.lazy and p.current.kind == tkPlus:
    result.possessive = true
    p.advance()

#
# Lookbehind helpers
#

proc consumeLookbehindPrefix(p: var RegexParser): int =
  ## Current token is '<' (just after '(?'). If the next token is '='
  ## or '!', consume the lookbehind prefix and return 1 (positive) or
  ## 2 (negative); otherwise restore the parser state and return 0
  ## (the '<' belongs to a named capture group).
  let savedLexer = p.lexer
  let savedCurrent = p.current
  let savedPrev = p.prev
  p.advance()   # consume '<'
  if p.current.kind == tkChar and p.current.lexeme == "=":
    p.advance()
    return 1
  if p.current.kind == tkChar and p.current.lexeme == "!":
    p.advance()
    return 2
  p.lexer = savedLexer
  p.current = savedCurrent
  p.prev = savedPrev
  0

proc lookbehindWidth*(n: RegexNode): tuple[ok: bool, width: int] =
  ## Fixed byte width of a lookbehind body, when it has one. Variable-
  ## width bodies (unbounded/ranged quantifiers, alternations whose
  ## branches differ) are rejected: the VM evaluates lookbehind by
  ## running the body anchored at `pos - width`.
  case n.kind
  of rnChar, rnDot, rnCharClass:
    result = (true, 1)
  of rnEscaped:
    result = (true, if n.escape in {'b', 'B'}: 0 else: 1)
  of rnAnchorStart, rnAnchorEnd, rnEmpty, rnLookahead:
    result = (true, 0)
  of rnConcat:
    result = (true, 0)
    for c in n.children:
      let r = lookbehindWidth(c)
      if not r.ok: return (false, 0)
      result.width += r.width
  of rnAlternation:
    var w = -1
    for c in n.children:
      let r = lookbehindWidth(c)
      if not r.ok: return (false, 0)
      if w < 0: w = r.width
      elif r.width != w: return (false, 0)
    result = (true, if w < 0: 0 else: w)
  of rnGroup:
    result = lookbehindWidth(n.child)
  of rnQuantifier:
    if n.min == n.max:
      let r = lookbehindWidth(n.operand)
      if r.ok:
        result = (true, n.min * r.width)
      else:
        result = (false, 0)
    else:
      result = (false, 0)
  else:
    result = (false, 0)

#
# Atom: the smallest unit
#
proc parseAtom(p: var RegexParser): RegexNode =
  let tok = p.current

  case tok.kind
  of tkChar:
    p.advance()
    if tok.lexeme.len == 1:
      result = node(rnChar, tok, p.flags)
      result.ch = tok.lexeme[0]
    else:
      # Decoded \x/\u escapes may carry several UTF-8 bytes; expand each
      # byte into its own rnChar (same as multi-digit numbers below).
      var parts: seq[RegexNode]
      for byteCh in tok.lexeme:
        let n = node(rnChar, tok, p.flags)
        n.ch = byteCh
        parts.add(n)
      result = RegexNode(kind: rnConcat, line: tok.line,
                         col: tok.col, pos: tok.pos, rxFlags: p.flags,
                         children: parts)

  of tkNumber:
    p.advance()
    # A number token may be multi-digit (e.g. "1234") outside a quantifier.
    # Expand each digit into a separate rnChar; wrap multi-char in rnConcat.
    if tok.lexeme.len == 1:
      result = node(rnChar, tok, p.flags)
      result.ch = tok.lexeme[0]
    else:
      var parts: seq[RegexNode]
      for ch in tok.lexeme:
        let n = node(rnChar, tok, p.flags)
        n.ch = ch
        parts.add(n)
      result = RegexNode(kind: rnConcat, line: tok.line,
                         col: tok.col, pos: tok.pos, rxFlags: p.flags,
                         children: parts)

  of tkEscaped:
    p.advance()
    if tok.lexeme[0] in {'1'..'9'}:
      # Numeric backreference: the group must already be defined
      # (Python/PCRE require this; forward references are errors).
      let idx = ord(tok.lexeme[0]) - ord('0')
      if idx > p.captureCount:
        p.lexer.error("Invalid group reference \\" & tok.lexeme[0] &
          " (only " & $p.captureCount & " group(s) defined so far)")
      result = node(rnBackref, tok, p.flags)
      result.refIndex = idx
    else:
      result = node(rnEscaped, tok, p.flags)
      result.escape = tok.lexeme[0]

  of tkDot:
    p.advance()
    result = node(rnDot, tok, p.flags)

  of tkCaret:
    p.advance()
    result = node(rnAnchorStart, tok, p.flags)

  of tkDollar:
    p.advance()
    result = node(rnAnchorEnd, tok, p.flags)

  of tkLParen:
    p.advance()
    if p.current.kind == tkQuestion:
      p.advance()
      var lbKind = 0
      if p.current.kind == tkChar and p.current.lexeme == "<":
        lbKind = p.consumeLookbehindPrefix()
      if lbKind != 0:
        # Lookbehind assertion (?<=...) / (?<!...), fixed width only.
        let savedFlags = p.flags
        let inner = parseAlternation(p)
        p.flags = savedFlags
        if not lookbehindWidth(inner).ok:
          p.lexer.error("Lookbehind body must have a fixed width")
        eat(p, tkRParen)
        result = node(rnLookahead, tok, p.flags)
        result.behind = true
        result.negative = lbKind == 2
        result.body = inner
      elif p.current.kind == tkChar and p.current.lexeme in ["=", "!"]:
        # Lookahead assertion (?=...) / (?!...): zero-width, captures
        # inside a positive lookahead are retained (PCRE semantics).
        let negated = p.current.lexeme == "!"
        p.advance()
        let savedFlags = p.flags
        let inner = parseAlternation(p)
        p.flags = savedFlags
        eat(p, tkRParen)
        result = node(rnLookahead, tok, p.flags)
        result.negative = negated
        result.body = inner
      elif p.current.kind == tkChar and p.current.lexeme == ">":
        # Atomic group (?>...): once it matches, alternatives inside
        # are never retried (compile to opAtomicBegin/End; executed by
        # the backtracking VM path).
        p.advance()
        let savedFlags = p.flags
        let inner = parseAlternation(p)
        p.flags = savedFlags
        eat(p, tkRParen)
        result = node(rnGroup, tok, p.flags)
        result.capture = false
        result.index = 0
        result.atomic = true
        result.child = inner
      elif p.current.kind == tkChar and p.current.lexeme == "#":
        # Comment group (?#...) — skip to ')', matches empty
        while not p.atEnd() and p.current.kind != tkRParen:
          p.advance()
        eat(p, tkRParen)
        result = node(rnEmpty, tok, p.flags)
      elif p.current.kind == tkChar and p.current.lexeme == ":":
        # Non-capturing group (?:...)
        p.advance()
        let savedFlags = p.flags
        let inner = parseAlternation(p)
        p.flags = savedFlags
        eat(p, tkRParen)
        result = node(rnGroup, tok, p.flags)
        result.capture = false
        result.index   = 0
        result.child   = inner
      elif p.current.kind == tkChar and p.current.lexeme in ["P", "<"]:
        # Named capture group (?P<name>...) / (?<name>...), or named
        # backreference (?P=name) resolved against groups defined so far.
        var backrefDone = false
        if p.current.lexeme == "P":
          p.advance()   # consume 'P'
          if p.current.kind == tkChar and p.current.lexeme == "=":
            p.advance()   # consume '='
            var refName = ""
            while not p.atEnd() and p.current.kind != tkRParen:
              refName.add(p.current.lexeme)
              p.advance()
            eat(p, tkRParen)
            var refIndex = -1
            for i, n in p.captureNames:
              if n.len > 0 and n == refName:
                refIndex = i + 1
                break
            if refIndex < 0:
              p.lexer.error("Unknown group name '" & refName &
                "' in backreference '(?P=name)'")
            result = node(rnBackref, tok, p.flags)
            result.refName = refName
            result.refIndex = refIndex
            backrefDone = true
          elif not (p.current.kind == tkChar and p.current.lexeme == "<"):
            p.lexer.error("Expected '<' for named capture group, got '" & p.current.lexeme & "'")
          else:
            p.advance()   # consume '<'
        else:
          p.advance()   # consume '<'; first name token is now current
          if p.current.kind == tkChar and p.current.lexeme in ["=", "!"]:
            p.lexer.error("Lookbehind group '(?<" & p.current.lexeme &
              "...' is not supported")
        if not backrefDone:
          # collect name until '>'
          var groupName = ""
          while not p.atEnd() and
                not (p.current.kind == tkChar and p.current.lexeme == ">"):
            groupName.add(p.current.lexeme)
            p.advance()
          if p.current.kind != tkChar or p.current.lexeme != ">":
            p.lexer.error("Unterminated named capture group name, expected '>'")
          p.advance()   # consume '>'
          let captureIdx = p.captureCount
          inc p.captureCount
          p.captureNames.add(groupName)
          let savedFlags = p.flags
          let inner = parseAlternation(p)
          p.flags = savedFlags
          eat(p, tkRParen)
          result = node(rnGroup, tok, p.flags)
          result.capture   = true
          result.index     = captureIdx
          result.groupName = groupName
          result.child     = inner
      elif (p.current.kind == tkChar and p.current.lexeme.len == 1 and
            p.current.lexeme[0] in {'i', 'm', 's', 'x'}) or
           p.current.kind == tkHyphen:
        # Flag group: (?flags) applies to the rest of the enclosing
        # group; (?flags:...) is a scoped non-capturing group. Letters
        # after '-' are turned off: (?i-m:...).
        var newFlags = p.flags
        var negating = false
        var seenDash = false
        while (p.current.kind == tkChar and p.current.lexeme.len == 1 and
               p.current.lexeme[0] in {'i', 'm', 's', 'x'}) or
              p.current.kind == tkHyphen:
          let fc = if p.current.kind == tkHyphen: '-' else: p.current.lexeme[0]
          p.advance()
          if fc == '-':
            if seenDash:
              p.lexer.error("Duplicate '-' in flag group '(?...'")
            seenDash = true
            negating = true
            continue
          let val = not negating
          case fc
          of 'i': newFlags.caseInsensitive = val
          of 'm': newFlags.multiLine = val
          of 's': newFlags.dotAll = val
          of 'x': newFlags.extended = val
          else: discard
        if p.current.kind == tkRParen:
          p.flags = newFlags
          p.advance()
          result = node(rnEmpty, tok, newFlags)
        elif p.current.kind == tkChar and p.current.lexeme == ":":
          p.advance()
          let savedFlags = p.flags
          p.flags = newFlags
          p.skipIgnored()
          let inner = parseAlternation(p)
          p.flags = savedFlags
          eat(p, tkRParen)
          result = node(rnGroup, tok, savedFlags)
          result.capture = false
          result.index   = 0
          result.child   = inner
        else:
          p.lexer.error("Expected ':' or ')' after flags in '(?...' group, got '" &
                        p.current.lexeme & "'")
      else:
        p.lexer.error("Unsupported group syntax '(?" & p.current.lexeme &
          "' (supported: (?: (?P<name> (?<name> (?flags) (?flags:...) (?#...)")
    else:
      let captureIdx = p.captureCount
      inc p.captureCount
      p.captureNames.add("")
      let savedFlags = p.flags
      let inner = parseAlternation(p)
      p.flags = savedFlags
      eat(p, tkRParen)
      result = node(rnGroup, tok, p.flags)
      result.capture = true
      result.index   = captureIdx
      result.child   = inner

  of tkLBracket:
    p.inCharClass = true   # first class token must not be extended-skipped
    p.lexer.octalEscapes = true
    p.advance()
    result = parseCharClass(p)
  
  of tkHyphen:
    # Outside a character class, '-' is just a literal character.
    p.advance()
    result = node(rnChar, tok, p.flags)
    result.ch = '-'

  of tkComma:
    # ',' outside a {n,m} quantifier is a literal character.
    p.advance()
    result = node(rnChar, tok, p.flags)
    result.ch = ','

  else:
    p.lexer.error("Unexpected token '" & tok.lexeme & "' (" & $tok.kind & ")")

#
# Quantified: atom followed by optional quantifier
#
proc parseQuantified(p: var RegexParser): RegexNode =
  var a = parseAtom(p)
  if p.current.kind in {tkStar, tkPlus, tkQuestion, tkLBrace}:
    a = parseQuantifier(p, a)
  return a

#
# Concat: one or more quantified atoms
#
proc parseConcat(p: var RegexParser): RegexNode =
  var parts: seq[RegexNode]
  while not p.atEnd() and
        p.current.kind notin {tkPipe, tkRParen, tkRBracket}:
    let a = parseQuantified(p)
    if a == nil: break
    parts.add(a)

  case parts.len
  of 0:
    # Empty alternation branch or group body: `a|`, `|a`, `()`.
    # The wholly empty pattern is rejected in `parse` instead.
    result = RegexNode(kind: rnEmpty, line: p.current.line,
                       col: p.current.col, pos: p.current.pos,
                       rxFlags: p.flags)
  of 1: return parts[0]
  else:
    result = RegexNode(kind: rnConcat, rxFlags: p.flags)
    result.children = parts

#
# Alternation: concat ('|' concat)*
#
proc parseAlternation(p: var RegexParser): RegexNode =
  var branches: seq[RegexNode]
  branches.add(parseConcat(p))
  while p.check(tkPipe):
    p.advance()
    branches.add(parseConcat(p))

  case branches.len
  of 1: return branches[0]
  else:
    let tok = branches[0]
    result = RegexNode(kind: rnAlternation,
                       line: tok.line, col: tok.col, pos: tok.pos,
                       rxFlags: p.flags, children: branches)

#
# Public API
#
proc initRegexParser*(input: string; opts: RegexOptions): RegexParser =
  result.lexer = initRegexLexer(input)
  result.flags = opts
  result.advance()

proc initRegexParser*(mf: MemFile; opts: RegexOptions): RegexParser =
  result.lexer = initRegexLexer(mf)
  result.flags = opts
  result.advance()

proc initRegexParser*(input: string): RegexParser =
  initRegexParser(input, defaultRegexOptions())

proc initRegexParser*(mf: MemFile): RegexParser =
  initRegexParser(mf, defaultRegexOptions())

proc parse*(p: var RegexParser): RegexNode =
  # Parse a single regex expression.
  result = parseAlternation(p)
  if result.kind == rnEmpty:
    p.lexer.error("Empty pattern")
  if not p.atEnd():
    p.lexer.error("Unexpected token after expression: '" & p.current.lexeme & "'")

proc close*(p: var RegexParser) =
  p.lexer.close()

#
# Debug printer
#
proc `$`*(n: RegexNode, indent = 0): string =
  let pad = "  ".repeat(indent)
  case n.kind
  of rnChar:        pad & "Char(" & $n.ch & ")"
  of rnEscaped:     pad & "Escaped(\\" & $n.escape & ")"
  of rnDot:         pad & "Dot"
  of rnAnchorStart: pad & "AnchorStart(^)"
  of rnAnchorEnd:   pad & "AnchorEnd($)"
  of rnEmpty:       pad & "Empty"
  of rnConcat:
    var s = pad & "Concat\n"
    for c in n.children: s.add(`$`(c, indent + 1) & "\n")
    s
  of rnAlternation:
    var s = pad & "Alternation\n"
    for c in n.children: s.add(`$`(c, indent + 1) & "\n")
    s
  of rnGroup:
    pad & "Group(capture=" & $n.capture & ", idx=" & $n.index & ")\n" &
    `$`(n.child, indent + 1)
  of rnCharClass:
    var s = pad & "CharClass(negated=" & $n.negated & ")\n"
    for item in n.items:
      if item.isRange: s.add(pad & "  Range(" & $item.lo & "-" & $item.hi & ")\n")
      else:            s.add(pad & "  Char(" & $item.ch & ")\n")
    s
  of rnLookahead:
    pad & "Lookahead(negative=" & $n.negative & ")\n" & `$`(n.body, indent + 1)
  of rnBackref:
    if n.refName.len > 0:
      pad & "Backref(name=" & n.refName & ", idx=" & $n.refIndex & ")"
    else:
      pad & "Backref(\\" & $n.refIndex & ")"
  of rnQuantifier:
    let maxStr = if n.max == -1: "∞" else: $n.max
    pad & "Quantifier(" & $n.qkind & " " & $n.min & ".." & maxStr &
    (if n.lazy: " lazy" else: "") &
    (if n.possessive: " possessive" else: "") & ")\n" & `$`(n.operand, indent + 1)

proc captureCount*(p: RegexParser): lent int =
  p.captureCount

when isMainModule:
  import std/strformat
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
    var p = initRegexParser(pat)
    let ast = p.parse()
    echo `$`(ast)