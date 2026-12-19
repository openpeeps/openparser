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
      child*: RegexNode
    of rnCharClass:
      negated*: bool
      items*: seq[CharClassItem]
    of rnQuantifier:
      qkind*: RegexQuantifierKind
      min*: int
      max*: int               # -1 = infinity
      lazy*: bool
      operand*: RegexNode
    of rnLookahead:
      negative*: bool         # true for (?!...), false for (?=...)
      body*: RegexNode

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
# Character class  [abc]  [^a-z0-9]
#
proc parseCharClass(p: var RegexParser): RegexNode =
  let startTok = p.prev           # already consumed '['
  result = node(rnCharClass, startTok, p.flags)

  if p.check(tkCaret):
    result.negated = true
    p.advance()

  while not p.check(tkRBracket) and not p.atEnd():
    let loTok = p.current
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

  p.inCharClass = false   # restore extended-mode skipping after ']'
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
      if p.current.kind == tkChar and p.current.lexeme in ["=", "!"]:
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
        p.lexer.error("Atomic group '(?>...)' is not supported")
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
        # Named capture group (?P<name>...) or (?<name>...).
        # (?P=name) backrefs and (?<= / (?<! lookbehind are rejected.
        if p.current.lexeme == "P":
          p.advance()   # consume 'P'
          if p.current.kind == tkChar and p.current.lexeme == "=":
            p.lexer.error("Named backreference '(?P=name)' is not supported")
          if not (p.current.kind == tkChar and p.current.lexeme == "<"):
            p.lexer.error("Expected '<' for named capture group, got '" & p.current.lexeme & "'")
          p.advance()   # consume '<'
        else:
          p.advance()   # consume '<'; first name token is now current
          if p.current.kind == tkChar and p.current.lexeme in ["=", "!"]:
            p.lexer.error("Lookbehind group '(?<" & p.current.lexeme &
              "...' is not supported")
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
  of rnQuantifier:
    let maxStr = if n.max == -1: "∞" else: $n.max
    pad & "Quantifier(" & $n.qkind & " " & $n.min & ".." & maxStr &
    (if n.lazy: " lazy" else: "") & ")\n" & `$`(n.operand, indent + 1)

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