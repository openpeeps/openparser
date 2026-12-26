# A collection of tiny parsers and dumpers
#
# (c) 2026 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/openparser

## This module implements an XML parser and serializer for Nim language.
##
## It can convert Nim objects, tables and arrays to XML strings and vice versa.
## It also provides compile-time options for customizing the serialization process.
##
## This XML implementation has a similar API to the JSON module and is designed
## to work with memory-mapped files and provide a flexible and extensible
## serialization/deserialization mechanism.

import std/[macros, strutils, options, tables,
            critbits, typetraits, memfiles]

import ./private/[types, lexutils]
when not defined(openparserXmlNoSimd) and (defined(amd64) or defined(i386)):
  import ./private/xml_simd

type
  XmlPolicy* = enum
    ## Mismatched-close-tag handling for DOM parsing
    xpLenient
      ## Skip mismatched closing tags (default, backwards compatible)
    xpStrict
      ## Raise `OpenParserXmlError` on mismatched closing tags

  XmlOptions* = ref object
    ## Options for XML serialization
    pretty: bool
      ## Whether to pretty-print the XML output
    skipFields*: seq[string]
      ## Fields to skip during serialization
    skipNulls: bool
      ## Whether to skip fields that are null
    skipDefaults: bool
      ## Whether to skip fields that have default values
    skipUnknownFields*: bool = true
      ## Whether to ignore unknown fields during deserialization
    indentSize: int = 2
      ## Number of spaces to use for indentation when pretty-printing XML
    newLine: string = "\n"
      ## Newline character(s) to use when pretty-printing XML
    rootTag*: string
      ## Override the root element tag name (default: type name)
    preserveComments*: bool = true
      ## Whether to preserve comments in the DOM tree
    allowDoctype*: bool = true
      ## Whether to allow DOCTYPE declarations
    allowProcessingInstructions*: bool = true
      ## Whether to allow processing instructions
    policy*: XmlPolicy = xpLenient
      ## Close-tag mismatch handling for DOM parsing

  #
  # XML Token kinds
  #
  XmlTokenKind* = enum
    ## XmlToken kinds for XML parsing
    xtkEof = "<EOF>"
    xtkTagOpen = "<name>"
    xtkTagClose = "</name>"
    xtkSelfClosing = "/>"
    xtkEndTagClose = ">"
    xtkAttributeName = "<attribute-name>"
    xtkEquals = "="
    xtkAttributeValue = "<attribute-value>"
    xtkText = "<text>"
    xtkComment = "<comment>"
    xtkCdata = "<![CDATA[...]]>"
    xtkProlog = "<?...?>"
    xtkDoctype = "<!DOCTYPE>"

  XmlLexer = ref object
    input: string
    data: ptr UncheckedArray[char]
    len, pos, line, col: int
    startOffset: int
      ## Index of the first real content byte (3 when a UTF-8 BOM was skipped)
    current: char
    inTag: bool

  XmlToken* = ref object
    ## Represents a single token produced by the XML lexer
    kind*: XmlTokenKind
    value*: string
    tag*: string
      ## Tag name for xtkTagOpen/xtkTagClose/xtkSelfClosing
    line*, col*, pos*: int

  XmlParser* = object
    lexer: XmlLexer
    prev*, curr*, next*: XmlToken
    currentField*: Option[string]
      ## The name of the current field being parsed, if applicable
    options: XmlOptions
    lvl: int

  OpenParserXmlError* = object of CatchableError

  XmlNodeKind* = enum
    ## The kind of an XML node
    xnElement
    xnText
    xnComment
    xnCdata
    xnProlog
    xnDoctype

  XmlNode* {.acyclic.} = ref object
    ## Represents a node in the XML DOM tree
    case kind*: XmlNodeKind
    of xnElement:
      tag*: string
      attrs*: OrderedTable[string, string]
      children*: seq[XmlNode]
    of xnText:
      text*: string
    of xnComment:
      comment*: string
    of xnCdata:
      cdata*: string
    of xnProlog:
      prolog*: string
    of xnDoctype:
      doctype*: string

  XML* = string
    ## A simple alias for XML strings

template skippable*() {.pragma.}

const
  invalidToken* = "Invalid token `$1`"
  errorEndOfFile* = "Unexpected EOF while parsing `$1`"
  unexpectedToken* = "Unexpected token `$1`"
  unexpectedTokenExpected* = "Got `$1`, expected $2"
  unexpectedChar* = "Unexpected character `$1`"

proc error*(l: var XmlLexer, msg: string) =
  let context = getContext(l)
  raise newException(OpenParserXmlError, ("\n" & context & "\n" & "Error ($1:$2) " % [$l.line, $l.col]) & msg)

proc error*(p: var XmlParser, msg: string) =
  var atPos = p.lexer.pos
  var atLine = p.lexer.line
  var atCol = p.lexer.col

  if p.curr != nil:
    atPos = p.curr.pos
    atLine = p.curr.line
    atCol = p.curr.col

  let context = getContext(p.lexer, atPos)
  raise newException(
    OpenParserXmlError,
    ("\n" & context & "\n" & "Error ($1:$2) " % [$atLine, $atCol]) & msg
  )

proc openReadOnly*(filename: string, allowRemap = false,
                   mapFlags = cint(-1)): MemFile {.inline.} =
  ## Convenience helper for read-only memory-mapped file opening.
  open(filename, mode = fmRead, allowRemap = allowRemap, mapFlags = mapFlags)

proc isMapped*(m: MemFile): bool {.inline.} =
  ## True when this MemFile currently has a valid mapped region.
  m.mem != nil and m.size > 0

proc newXmlLexer*(input: string): XmlLexer =
  result = XmlLexer(input: input, data: nil, len: input.len, pos: 0, line: 1, col: 1)
  # Strip an optional UTF-8 BOM (allowed at the very start per XML 1.0 §4.3.3)
  if input.len >= 3 and input[0] == '\xEF' and input[1] == '\xBB' and input[2] == '\xBF':
    result.pos = 3
    result.startOffset = 3
  result.current = result.charAt(result.pos)

proc newXmlLexer*(mem: pointer, size: int): XmlLexer =
  result = XmlLexer(data: cast[ptr UncheckedArray[char]](mem), len: size, pos: 0, line: 1, col: 1)
  if size >= 3 and result.charAt(0) == '\xEF' and result.charAt(1) == '\xBB' and
      result.charAt(2) == '\xBF':
    result.pos = 3
    result.startOffset = 3
  result.current = result.charAt(result.pos)

# Forward declarations
proc dumpHook*(s: var string, val: string)
proc dumpHook*(s: var string, val: Integers)
proc dumpHook*(s: var string, val: float32|float64)
proc dumpHook*(s: var string, val: bool)
proc dumpHook*(s: var string, val: tuple)
proc dumpHook*(s: var string, val: object)
proc dumpHook*[T](s: var string, val: ref T)
proc dumpHook*(s: var string, val: pointer)
proc dumpHook*(s: var string, v: enum)
proc dumpHook*[K: string, V](s: var string, val: AnyTable[K, V])
proc dumpHook*[T](s: var string, val: set[T])
proc dumpHook*[T: distinct](s: var string, v: T)
proc dumpHook*(s: var string, v: XmlNode)
proc dumpHook*(s: var string, v: char)
proc dumpHook*[T](s: var string, v: seq[T])
proc dumpHook*[N, T](s: var string, v: array[N, T])
proc dumpHook*[T](s: var string, v: Option[T])
proc dumpHook*[T](s: var string, v: CritBitTree[T])

# ---------------------------------------------------------------------------
# Entity decoding
# ---------------------------------------------------------------------------

proc decodeEntity(l: var XmlLexer, buf: var string) =
  ## Decode an XML entity starting after the '&'
  advance(l) # skip '&'
  if l.current == '#':
    advance(l)
    var codePoint: int
    if l.current == 'x' or l.current == 'X':
      advance(l) # skip 'x'
      while l.current in {'0'..'9', 'a'..'f', 'A'..'F'}:
        codePoint = codePoint * 16 + (case l.current
        of '0'..'9': ord(l.current) - ord('0')
        of 'a'..'f': ord(l.current) - ord('a') + 10
        of 'A'..'F': ord(l.current) - ord('A') + 10
        else: 0)
        advance(l)
    else:
      while l.current in {'0'..'9'}:
        codePoint = codePoint * 10 + (ord(l.current) - ord('0'))
        advance(l)
    if l.current != ';':
      l.error("Expected ';' after numeric entity")
    advance(l)
    # XML 1.0 §2.2 Char production: #x9 | #xA | #xD | [#x20-#xD7FF] |
    # [#xE000-#xFFFD] | [#x10000-#x10FFFF]
    let validChar = codePoint == 0x9 or codePoint == 0xA or codePoint == 0xD or
      (codePoint >= 0x20 and codePoint <= 0xD7FF) or
      (codePoint >= 0xE000 and codePoint <= 0xFFFD) or
      (codePoint >= 0x10000 and codePoint <= 0x10FFFF)
    if not validChar:
      l.error("Invalid character reference `&#" & $codePoint & ";`")
    # Encode as UTF-8
    if codePoint < 128:
      buf.add(char(codePoint))
    elif codePoint < 2048:
      buf.add(char(0xC0 or (codePoint shr 6)))
      buf.add(char(0x80 or (codePoint and 0x3F)))
    elif codePoint < 65536:
      buf.add(char(0xE0 or (codePoint shr 12)))
      buf.add(char(0x80 or ((codePoint shr 6) and 0x3F)))
      buf.add(char(0x80 or (codePoint and 0x3F)))
    else:
      buf.add(char(0xF0 or (codePoint shr 18)))
      buf.add(char(0x80 or ((codePoint shr 12) and 0x3F)))
      buf.add(char(0x80 or ((codePoint shr 6) and 0x3F)))
      buf.add(char(0x80 or (codePoint and 0x3F)))
  else:
    var entity = ""
    while l.current in {'a'..'z', 'A'..'Z', '0'..'9'}:
      entity.add(l.current)
      advance(l)
    if l.current != ';':
      l.error("Expected ';' after entity name")
    advance(l)
    case entity
    of "amp":  buf.add('&')
    of "lt":   buf.add('<')
    of "gt":   buf.add('>')
    of "quot": buf.add('"')
    of "apos": buf.add('\'')
    else: l.error("Unknown entity `" & entity & "`")

# ---------------------------------------------------------------------------
# Lexer
# ---------------------------------------------------------------------------

proc isNameStartChar(c: char): bool {.inline.} =
  ## XML 1.0 §2.3 NameStartChar (ASCII subset; bytes >= 0x80 accepted
  ## leniently as non-ASCII letters)
  c in {'A'..'Z', 'a'..'z', '_', ':'} or ord(c) >= 128

proc checkName(l: var XmlLexer, name: string, what: string) {.inline.} =
  ## Enforce non-empty names with a valid start character
  if name.len == 0:
    l.error("Expected " & what & " name, found `" & $l.current & "`")
  if not isNameStartChar(name[0]):
    l.error("Invalid " & what & " name `" & name & "`")

proc readText(l: var XmlLexer, tok: var XmlToken) =
  ## Read text content from the input, decoding entities.
  ## End-of-line sequences (`\r\n`, `\r`) are normalized to `\n` (§2.11).
  let buf = if l.data != nil: l.data else: cast[ptr UncheckedArray[char]](unsafeAddr l.input[0])
  tok.value = ""
  while l.current notin {'<', '\0'}:
    if l.current == '&':
      decodeEntity(l, tok.value)
    elif l.current == '\r' or l.current == '\n':
      # EOL normalization: CRLF and CR become a single LF
      if l.current == '\r' and l.charAt(l.pos + 1) == '\n':
        advance(l)
      inc l.line
      l.col = 0
      advance(l)
      tok.value.add('\n')
    else:
      when not defined(openparserXmlNoSimd) and (defined(amd64) or defined(i386)):
        # Scan forward for the next '<', '&' or CR using SIMD
        let startPos = l.pos
        var endPos = scanTextRun(cast[ptr char](buf), l.pos, l.len)
        if endPos < 0: endPos = l.len
        let copyLen = endPos - startPos
        if copyLen > 0:
          let oldLen = tok.value.len
          tok.value.setLen(oldLen + copyLen)
          copyMem(addr tok.value[oldLen], addr buf[startPos], copyLen)
          # Count newlines in the copied chunk for line tracking
          var lastNl = -1
          for i in startPos ..< endPos:
            if buf[i] == '\n':
              inc l.line
              lastNl = i
          if lastNl >= 0:
            l.col = endPos - lastNl - 1
          else:
            l.col += copyLen
        l.pos = endPos
        l.current = l.charAt(l.pos)
        # If we stopped at '&' or CR, handle it on the next iteration
        if l.current == '&' or l.current == '\r':
          continue
        else:
          break
      else:
        tok.value.add(l.current)
        advance(l)
  # `]]>` must not appear in content (§2.4)
  if tok.value.contains("]]>"):
    l.error("Unexpected `]]>` in text content")
  tok.kind = xtkText

proc readAttrValue(l: var XmlLexer, quote: char): string =
  ## Read an attribute value between quotes, decoding entities.
  ## Line breaks are normalized to spaces (§3.3.3); a literal `<`
  ## in the value is a well-formedness error.
  advance(l) # skip opening quote
  result = ""
  while true:
    if l.current == quote:
      advance(l) # skip closing quote
      return
    if l.current == '\0':
      l.error("Unterminated attribute value")
    if l.current == '&':
      decodeEntity(l, result)
    elif l.current == '<':
      l.error("Unexpected `<` in attribute value")
    elif l.current == '\r' or l.current == '\n':
      # EOL normalization (§2.11) then attribute-value normalization (§3.3.3)
      if l.current == '\r' and l.charAt(l.pos + 1) == '\n':
        advance(l)
      inc l.line
      l.col = 0
      advance(l)
      result.add(' ')
    elif l.current == '\t':
      # Tabs normalize to spaces in attribute values (§3.3.3)
      advance(l)
      result.add(' ')
    else:
      when not defined(openparserXmlNoSimd) and (defined(amd64) or defined(i386)):
        let buf = if l.data != nil: l.data else: cast[ptr UncheckedArray[char]](unsafeAddr l.input[0])
        let startPos = l.pos
        var endPos = scanAttrValueEnd(cast[ptr char](buf), l.pos, l.len, quote)
        if endPos < 0: endPos = l.len
        let copyLen = endPos - startPos
        if copyLen > 0:
          let oldLen = result.len
          result.setLen(oldLen + copyLen)
          copyMem(addr result[oldLen], addr buf[startPos], copyLen)
          # Fold tabs/newlines to spaces and track lines in the chunk
          var lastNl = -1
          for i in startPos ..< endPos:
            if buf[i] == '\n':
              inc l.line
              lastNl = i
              result[oldLen + (i - startPos)] = ' '
            elif buf[i] == '\t':
              result[oldLen + (i - startPos)] = ' '
          if lastNl >= 0:
            l.col = endPos - lastNl - 1
          else:
            l.col += copyLen
        l.pos = endPos
        l.current = l.charAt(l.pos)
        if l.current == '&' or l.current == '\r':
          continue
        elif l.current == '<':
          l.error("Unexpected `<` in attribute value")
        else:
          break # closing quote or EOF
      else:
        result.add(l.current)
        advance(l)
  if l.current == '\0':
    l.error("Unterminated attribute value")
  advance(l) # skip closing quote

proc readName(l: var XmlLexer): string =
  ## Read an XML name (tag or attribute name)
  when not defined(openparserXmlNoSimd) and (defined(amd64) or defined(i386)):
    let buf = if l.data != nil: l.data else: cast[ptr UncheckedArray[char]](unsafeAddr l.input[0])
    let startPos = l.pos
    var endPos = scanNameEnd(cast[ptr char](buf), l.pos, l.len)
    if endPos < 0: endPos = l.len
    let copyLen = endPos - startPos
    result = newString(copyLen)
    if copyLen > 0:
      copyMem(addr result[0], addr buf[startPos], copyLen)
    l.pos = endPos
    l.current = l.charAt(l.pos)
  else:
    result = ""
    while l.current in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', ':'} or
        ord(l.current) >= 128:
      result.add(l.current)
      advance(l)

proc nextToken(l: var XmlLexer): XmlToken =
  ## Produce the next token from the XML input
  if l.inTag:
    # In tag context: skip whitespace before attribute names, '=', '>', '/>'
    while l.current in {' ', '\t', '\n', '\r'}:
      if l.current == '\n':
        inc l.line
        l.col = 0
      advance(l)

  result = XmlToken(line: l.line, col: l.col, pos: l.pos)

  if l.inTag:
    # In tag context: handle attribute names, '=', values, '>', '/>'
    case l.current
    of '\0':
      result.kind = xtkEof
    of '>':
      advance(l)
      l.inTag = false
      result.kind = xtkEndTagClose
    of '/':
      advance(l) # skip '/'
      if l.current == '>':
        advance(l) # skip '>'
        l.inTag = false
        result.kind = xtkSelfClosing
      else:
        l.error(unexpectedChar % $l.current)
    of '=':
      advance(l)
      result.kind = xtkEquals
    of '"', '\'':
      # Attribute value (should not happen directly after whitespace skip)
      let quote = l.current
      result.kind = xtkAttributeValue
      result.value = readAttrValue(l, quote)
    of 'a'..'z', 'A'..'Z', '_', '-', '.', ':':
      # Attribute name
      result.kind = xtkAttributeName
      result.value = readName(l)
      checkName(l, result.value, "attribute")
    else:
      if ord(l.current) >= 128:
        # Non-ASCII attribute name (lenient non-ASCII Letter superset)
        result.kind = xtkAttributeName
        result.value = readName(l)
      else:
        l.error(unexpectedChar % $l.current)
  else:
    # Not in tag context
    case l.current
    of '\0':
      result.kind = xtkEof
    of '<':
      advance(l) # skip '<'
      case l.current
      of '/':
        # Closing tag
        advance(l) # skip '/'
        result.tag = readName(l)
        checkName(l, result.tag, "closing tag")
        result.kind = xtkTagClose
        # Skip whitespace before '>'
        while l.current in {' ', '\t', '\n', '\r'}:
          if l.current == '\n':
            inc l.line
            l.col = 0
          advance(l)
        if l.current != '>':
          l.error(unexpectedChar % $l.current)
        advance(l) # skip '>'
        l.inTag = false
      of '?':
        # Processing instruction (e.g. <?xml version="1.0"?>)
        advance(l) # skip '?'
        var piContent = ""
        while true:
          if l.current == '\0':
            l.error(errorEndOfFile % "processing instruction")
          if l.current == '?' and l.charAt(l.pos + 1) == '>':
            advance(l)
            advance(l)
            break
          piContent.add(l.current)
          advance(l)
        result.kind = xtkProlog
        result.value = piContent.strip()
      of '!':
        advance(l) # skip '!'
        if l.current == '-' and l.charAt(l.pos + 1) == '-':
          advance(l) # skip first '-'
          advance(l) # skip second '-'
          var commentContent = ""
          while true:
            if l.current == '\0':
              l.error(errorEndOfFile % "comment")
            if l.current == '-' and l.charAt(l.pos + 1) == '-' and l.charAt(l.pos + 2) == '>':
              advance(l)
              advance(l)
              advance(l)
              break
            commentContent.add(l.current)
            advance(l)
          # `--` must not occur inside comments (§2.5)
          if commentContent.contains("--"):
            l.error("Unexpected `--` inside comment")
          result.kind = xtkComment
          result.value = commentContent
        elif l.current == '[' and l.charAt(l.pos + 1) == 'C' and l.charAt(l.pos + 2) == 'D' and
             l.charAt(l.pos + 3) == 'A' and l.charAt(l.pos + 4) == 'T' and
             l.charAt(l.pos + 5) == 'A' and l.charAt(l.pos + 6) == '[':
          for _ in 0 ..< 7: advance(l) # skip '[CDATA['
          var cdataContent = ""
          while true:
            if l.current == '\0':
              l.error(errorEndOfFile % "CDATA section")
            if l.current == ']' and l.charAt(l.pos + 1) == ']' and l.charAt(l.pos + 2) == '>':
              advance(l)
              advance(l)
              advance(l)
              break
            cdataContent.add(l.current)
            advance(l)
          result.kind = xtkCdata
          result.value = cdataContent
        else:
          # DOCTYPE or invalid `<!...>` markup
          const doctypeKw = "DOCTYPE"
          var isDoctype = true
          for i, c in doctypeKw:
            if l.charAt(l.pos + i) != c:
              isDoctype = false
              break
          if not isDoctype:
            l.error("Unexpected character `!`, expected `!--`, `![CDATA[` or `!DOCTYPE`")
          for _ in 0 ..< doctypeKw.len: advance(l) # skip 'DOCTYPE'
          if l.current notin {' ', '\t', '\n', '\r'}:
            l.error("Expected whitespace after `DOCTYPE`")
          while l.current in {' ', '\t', '\n', '\r'}:
            if l.current == '\n':
              inc l.line
              l.col = 0
            advance(l)
          if not isNameStartChar(l.current):
            l.error("Expected root element name in DOCTYPE declaration")
          # Scan the declaration honouring quoted literals and the
          # internal subset `[...]`, so `>` inside either does not
          # terminate the declaration (§2.8, §4.1)
          var doctypeContent = "!DOCTYPE"
          var depth = 0
          var quote = '\0'
          while true:
            if l.current == '\0':
              l.error(errorEndOfFile % "DOCTYPE declaration")
            if quote != '\0':
              doctypeContent.add(l.current)
              if l.current == quote:
                quote = '\0'
              advance(l)
            elif l.current == '"' or l.current == '\'':
              quote = l.current
              doctypeContent.add(l.current)
              advance(l)
            elif l.current == '[':
              inc depth
              doctypeContent.add(l.current)
              advance(l)
            elif l.current == ']':
              if depth == 0:
                l.error("Unexpected `]` in DOCTYPE declaration")
              dec depth
              doctypeContent.add(l.current)
              advance(l)
            elif l.current == '>' and depth == 0:
              advance(l)
              break
            else:
              if l.current == '\n':
                inc l.line
                l.col = 0
              doctypeContent.add(l.current)
              advance(l)
          if depth != 0:
            l.error("Unterminated `[` in DOCTYPE declaration")
          result.kind = xtkDoctype
          result.value = doctypeContent.strip()
      else:
        # Opening tag
        let tagName = readName(l)
        checkName(l, tagName, "element")
        result.kind = xtkTagOpen
        result.tag = tagName
        l.inTag = true
    else:
      # Text content
      result.kind = xtkText
      readText(l, result)
    # After reading text, we're not in a tag

# ---------------------------------------------------------------------------
# Parser
# ---------------------------------------------------------------------------

proc nextToken(p: var XmlParser): XmlToken {.discardable.}

proc advance*(p: var XmlParser): XmlToken {.discardable.} =
  p.prev = p.curr
  p.curr = p.next
  p.next = p.nextToken()
  result = p.curr

proc expectSkip*(p: var XmlParser, tkind: XmlTokenKind) =
  if p.curr.kind != tkind:
    if p.curr.kind == xtkEof:
      p.error(errorEndOfFile % $tkind)
    else:
      p.error(unexpectedTokenExpected % [$p.curr.kind, $tkind])
  else:
    p.advance()

template ensureComma* {.inject.} =
  discard  # XML doesn't use commas, but keep for API parity

proc isWhitespaceOnly(s: string): bool =
  for c in s:
    if c notin {' ', '\t', '\n', '\r'}:
      return false
  true

# ---------------------------------------------------------------------------
# Prolog / epilogue handling (XML 1.0 §2.8, §4.3.1)
# ---------------------------------------------------------------------------

proc piTarget(content: string): string =
  ## The PITarget of a `<?...?>` body: up to the first whitespace
  var i = 0
  while i < content.len and content[i] notin {' ', '\t', '\n', '\r'}:
    inc i
  content[0 ..< i]

proc validateXmlDecl(p: var XmlParser, content: string) =
  ## Validate the `<?xml ...?>` declaration body (§2.8, §4.3.1):
  ## `xml` + version (required, first) + encoding? + standalone?, in order.
  var i = 3 # skip `xml`
  template skipS =
    while i < content.len and content[i] in {' ', '\t', '\n', '\r'}:
      inc i
  skipS()
  if i >= content.len:
    p.error("XML declaration must contain a version")
  var stage = 0 # version:0 < encoding:1 < standalone:2
  var seenVersion = false
  while true:
    skipS()
    if i >= content.len:
      break
    var name = ""
    while i < content.len and content[i] in {'A'..'Z', 'a'..'z'}:
      name.add(content[i])
      inc i
    if name.len == 0:
      p.error("Expected pseudo-attribute in XML declaration")
    skipS()
    if i >= content.len or content[i] != '=':
      p.error("Expected `=` after `" & name & "` in XML declaration")
    inc i
    skipS()
    if i >= content.len or (content[i] != '"' and content[i] != '\''):
      p.error("Expected quoted value for `" & name & "` in XML declaration")
    let quote = content[i]
    inc i
    var value = ""
    while i < content.len and content[i] != quote:
      if content[i] == '<' or content[i] == '&':
        p.error("Invalid character in XML declaration")
      value.add(content[i])
      inc i
    if i >= content.len:
      p.error("Unterminated value in XML declaration")
    inc i
    case name
    of "version":
      if seenVersion or stage != 0:
        p.error("`version` must be the first pseudo-attribute in the XML declaration")
      # VersionNum ::= '1.' [0-9]+
      if value.len < 3 or value[0] != '1' or value[1] != '.':
        p.error("Unsupported XML version `" & value & "`")
      for c in value[2 .. ^1]:
        if c notin {'0'..'9'}:
          p.error("Unsupported XML version `" & value & "`")
      seenVersion = true
      stage = 1
    of "encoding":
      if stage > 1:
        p.error("`encoding` must precede `standalone` in the XML declaration")
      # EncName ::= [A-Za-z] ([A-Za-z0-9._-])*
      if value.len == 0 or value[0] notin {'A'..'Z', 'a'..'z'}:
        p.error("Invalid encoding name `" & value & "`")
      for c in value:
        if c notin {'A'..'Z', 'a'..'z', '0'..'9', '.', '_', '-'}:
          p.error("Invalid encoding name `" & value & "`")
      stage = 2
    of "standalone":
      if value != "yes" and value != "no":
        p.error("`standalone` must be `yes` or `no` in the XML declaration")
      stage = 3
    else:
      p.error("Unknown pseudo-attribute `" & name & "` in XML declaration")
  if not seenVersion:
    p.error("XML declaration must contain a version")

proc checkPi(p: var XmlParser, tok: XmlToken, declAllowed: bool): bool =
  ## Validate a `<?...?>` token. Returns true when it was the XML declaration.
  ## Processing instructions whose target is `xml` (any case) are reserved (§2.6).
  let target = piTarget(tok.value)
  if target == "xml":
    if not declAllowed or tok.pos != p.lexer.startOffset:
      p.error("XML declaration `<?xml ...?>` is only allowed at the start of the document")
    validateXmlDecl(p, tok.value)
    return true
  if target.toLowerAscii() == "xml":
    p.error("Reserved processing instruction target `" & target & "`")
  if p.options != nil and not p.options.allowProcessingInstructions:
    p.error("Processing instructions are not allowed")
  return false

proc skipProlog(p: var XmlParser) =
  ## Consume the document prolog: XML declaration, comments, PIs,
  ## whitespace and at most one DOCTYPE (§2.8: `prolog ::= XMLDecl?
  ## Misc* (doctypedecl Misc*)?`).
  var seenDoctype = false
  while true:
    case p.curr.kind
    of xtkProlog:
      discard p.checkPi(p.curr, true)
      p.advance()
    of xtkDoctype:
      if seenDoctype:
        p.error("Duplicate DOCTYPE declaration")
      seenDoctype = true
      if p.options != nil and not p.options.allowDoctype:
        p.error("DOCTYPE declarations are not allowed")
      p.advance()
    of xtkComment:
      p.advance()
    of xtkText:
      if isWhitespaceOnly(p.curr.value):
        p.advance()
      else:
        p.error("Unexpected content before the root element")
    else:
      break

proc checkEpilogue(p: var XmlParser) =
  ## After the root element only Misc (comments, PIs, whitespace) may
  ## appear (§2.1: `document ::= prolog element Misc*`).
  while true:
    case p.curr.kind
    of xtkEof:
      return
    of xtkComment:
      p.advance()
    of xtkProlog:
      discard p.checkPi(p.curr, false)
      p.advance()
    of xtkText:
      if isWhitespaceOnly(p.curr.value):
        p.advance()
      else:
        p.error("Unexpected content after the root element")
    else:
      p.error("Unexpected content after the root element")

# ---------------------------------------------------------------------------
# Skip Values
# ---------------------------------------------------------------------------

proc skipValue*(p: var XmlParser) =
  ## Skip the current element (including all children)
  case p.curr.kind
  of xtkTagOpen:
    let tagName = p.curr.tag
    p.advance() # consume opening tag
    if p.curr.kind == xtkSelfClosing:
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
    while true:
      if p.curr.kind == xtkEof:
        p.error(errorEndOfFile % "element")
      if p.curr.kind == xtkTagClose and p.curr.tag == tagName:
        p.advance()
        break
      if p.curr.kind == xtkTagOpen:
        skipValue(p)
      else:
        p.advance()
  of xtkText, xtkComment, xtkCdata:
    p.advance()
  of xtkAttributeName, xtkEquals, xtkAttributeValue:
    p.advance()
  else:
    p.advance()

# ---------------------------------------------------------------------------
# Dump Hooks for XML Serialization
# ---------------------------------------------------------------------------

proc xmlEscape*(s: string): string =
  ## Escape a string for XML text content
  result = ""
  for c in s:
    case c
    of '&': result.add("&amp;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    of '\r': result.add("&#13;") # would normalize to LF on reparse (§2.11)
    else: result.add(c)

proc xmlAttrEscape*(s: string): string =
  ## Escape a string for XML attribute values.
  ## Tabs and line breaks are emitted as character references so they
  ## survive attribute-value normalization on reparse (§3.3.3).
  result = ""
  for c in s:
    case c
    of '&': result.add("&amp;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    of '"': result.add("&quot;")
    of '\'': result.add("&apos;")
    of '\t': result.add("&#9;")
    of '\n': result.add("&#10;")
    of '\r': result.add("&#13;")
    else: result.add(c)

proc dumpHook*[T: distinct](s: var string, v: T) =
  var x = cast[T.distinctBase](v)
  s.dumpHook(x)

proc dumpHook*[K: string, V](s: var string, val: AnyTable[K, V]) =
  when val is TableRef[K, V] or val is OrderedTableRef[K, V]:
    if val.isNil:
      return
  for k, item in val.pairs:
    s.add("<" & k & ">")
    dumpHook(s, item)
    s.add("</" & k & ">")

proc dumpHook*[T](s: var string, val: set[T]) =
  for item in val:
    s.add("<item>")
    dumpHook(s, item)
    s.add("</item>")

proc dumpHook*[T](s: var string, v: seq[T]) =
  for item in v:
    s.add("<item>")
    dumpHook(s, item)
    s.add("</item>")

proc dumpHook*(s: var string, val: string) =
  s.add(xmlEscape(val))

proc dumpHook*(s: var string, val: Integers) =
  s.add($val)

proc dumpHook*(s: var string, val: float32|float64) =
  s.add($val)

proc dumpHook*(s: var string, val: bool) =
  s.add($val)

proc dumpHook*[T, R](s: var string, val: T, renameVal: R, tag: string) =
  ## Shared object dumping with tag name support.
  when val is object or val is ref object:
    when isObjectVariant(val):
      const discName = discriminatorFieldName(val)
      s.add("<" & tag & " ")
      s.add(discriminatorField(val))
      s.add("=\"")
      s.add(xmlAttrEscape($discriminatorField(val)))
      s.add("\">")
      for fieldName, fieldVal in fieldPairs(val):
        if fieldName != discName:
          var wireName = fieldName
          when compiles(renameHook(renameVal, wireName)):
            renameHook(renameVal, wireName)
          s.add("<" & wireName & ">")
          dumpHook(s, fieldVal)
          s.add("</" & wireName & ">")
      s.add("</" & tag & ">")
    else:
      s.add("<" & tag & ">")
      var i = 0
      for fieldName, fieldVal in fieldPairs(val):
        var wireName = fieldName
        when compiles(renameHook(renameVal, wireName)):
          renameHook(renameVal, wireName)
        when fieldVal is object or fieldVal is ref object:
          dumpHook(s, fieldVal, renameVal, wireName)
        else:
          s.add("<" & wireName & ">")
          dumpHook(s, fieldVal)
          s.add("</" & wireName & ">")
        inc i
      s.add("</" & tag & ">")
  else:
    # Scalar value - just dump it with the tag
    s.add("<" & tag & ">")
    dumpHook(s, val)
    s.add("</" & tag & ">")

proc dumpHook*(s: var string, val: object) =
  ## Dump an object as an XML element.
  ## Uses type name as tag name.
  s.add("<" & name(type(val)) & ">")
  for fieldName, fieldVal in fieldPairs(val):
    var wireName = fieldName
    dumpHook(s, fieldVal, val, wireName)
  s.add("</" & name(type(val)) & ">")

proc dumpHook*[T](s: var string, val: ref T) =
  if val.isNil:
    s.add("null")
  else:
    dumpHook(s, val[], val, name(type(val)))

proc dumpHook*(s: var string, val: pointer) =
  if val == nil:
    s.add("null")
  else:
    s.add("<pointer>" & $cast[uint](val) & "</pointer>")

proc dumpHook*(s: var string, v: enum) =
  s.add($v)

proc dumpHook*(s: var string, val: tuple) =
  s.add("<tuple>")
  for k, v in val.fieldPairs:
    s.add("<" & k & ">")
    dumpHook(s, v)
    s.add("</" & k & ">")
  s.add("</tuple>")

proc dumpHook*(s: var string, v: XmlNode) =
  case v.kind
  of xnElement:
    s.add("<" & v.tag)
    for attrKey, attrVal in v.attrs:
      s.add(" " & attrKey & "=\"")
      s.add(xmlAttrEscape(attrVal))
      s.add("\"")
    if v.children.len == 0:
      s.add("/>")
    else:
      s.add(">")
      for child in v.children:
        dumpHook(s, child)
      s.add("</" & v.tag & ">")
  of xnText:
    s.add(xmlEscape(v.text))
  of xnComment:
    s.add("<!--" & v.comment & "-->")
  of xnCdata:
    s.add("<![CDATA[" & v.cdata & "]]>")
  of xnProlog:
    s.add("<?" & v.prolog & "?>")
  of xnDoctype:
    s.add("<!" & v.doctype & ">")

proc dumpHook*(s: var string, v: char) =
  s.add(xmlEscape($v))

proc dumpHook*[N, T](s: var string, v: array[N, T]) =
  for item in v:
    s.add("<item>")
    dumpHook(s, item)
    s.add("</item>")

proc dumpHook*[T](s: var string, v: Option[T]) =
  if v.isSome:
    dumpHook(s, v.get())

proc dumpHook*[T](s: var string, v: CritBitTree[T]) =
  for key, item in v:
    s.add("<" & key & ">")
    dumpHook(s, item)
    s.add("</" & key & ">")

# ---------------------------------------------------------------------------
# Parse Hooks for XML Deserialization
# ---------------------------------------------------------------------------

proc parseHook*(p: var XmlParser, v: var string)
proc parseHook*[T: float|float32|float64](p: var XmlParser, v: var T)
proc parseHook*(p: var XmlParser, v: var bool)
proc parseHook*[T](p: var XmlParser, v: var seq[T])
proc parseHook*[T: object](p: var XmlParser, v: var T)
proc parseHook*[T: ref object](p: var XmlParser, v: var T)
proc parseHook*[T: enum](p: var XmlParser, v: var T)
proc parseHook*[K: string, V](p: var XmlParser, v: var AnyTable[K, V])
proc parseHook*[T](p: var XmlParser, v: var set[T])
proc parseHook*[T: Integers](p: var XmlParser, v: var T)
proc parseHook*[T: tuple](p: var XmlParser, v: var T)
proc parseHook*[T: distinct](p: var XmlParser, v: var T)
proc parseHook*[T](p: var XmlParser, v: var Option[T])
proc parseHook*[N, T](p: var XmlParser, v: var array[N, T])
proc parseHook*[T](p: var XmlParser, v: var CritBitTree[T])
proc parseHook*(p: var XmlParser, v: var XmlNode)

proc copyLexerAt(l: XmlLexer, pos: int): XmlLexer =
  ## Shallow lexer copy restarted at `pos` for bounded lookahead.
  ## Shares the input string / mapped buffer; only position state is fresh.
  XmlLexer(input: l.input, data: l.data, len: l.len, pos: pos,
    line: 1, col: 1, startOffset: l.startOffset,
    current: l.charAt(pos), inTag: false)

proc seqItemMode(p: XmlParser): bool =
  ## Peek past the current open tag to decide how a `seq` field consumes it.
  ## Returns true when the element is a single item (self-closing or scalar
  ## content, e.g. repeated `<rom/>` siblings), false when it opens a
  ## container with element children or is empty (e.g. `<friends>`).
  ## Never raises: on unexpected input it returns false and the real parse
  ## reports the error with correct positions.
  try:
    var lx = copyLexerAt(p.lexer, p.curr.pos)
    if lx.nextToken().kind != xtkTagOpen:
      return false
    var tok = lx.nextToken() # first token after TagOpen
    while true:
      case tok.kind
      of xtkAttributeName:
        tok = lx.nextToken()
        if tok.kind != xtkEquals:
          return false
        tok = lx.nextToken()
        if tok.kind != xtkAttributeValue:
          return false
        tok = lx.nextToken()
        # tok is now SelfClosing, EndTagClose or the next AttributeName
      of xtkSelfClosing:
        return true
      of xtkEndTagClose:
        break
      else:
        return false
    # Past `>` of the open tag: inspect the content
    while true:
      tok = lx.nextToken()
      case tok.kind
      of xtkTagOpen:
        return false # element children -> container
      of xtkTagClose:
        return false # empty element -> container (zero items)
      of xtkText:
        if isWhitespaceOnly(tok.value):
          continue
        return true # scalar content -> item
      of xtkCdata:
        return true
      else:
        return false
  except OpenParserXmlError:
    return false

proc readElementContent(p: var XmlParser): string =
  ## Read text and CDATA content from within an element until closing tag
  result = ""
  while p.curr.kind notin {xtkTagClose, xtkEndTagClose, xtkSelfClosing, xtkEof}:
    case p.curr.kind
    of xtkText:
      result.add(p.curr.value)
    of xtkCdata:
      result.add(p.curr.value)
    of xtkComment:
      discard # skip comments in content
    of xtkProlog:
      discard p.checkPi(p.curr, false) # skip PIs in content
    else:
      break
    p.advance()

proc skipWhitespaceText(p: var XmlParser) =
  ## Skip whitespace-only text tokens
  while p.curr.kind == xtkText and isWhitespaceOnly(p.curr.value):
    p.advance()

#
# Scalar parse hooks
#
proc parseHook*(p: var XmlParser, v: var string) =
  ## Parse an XML element's text content into a string
  if p.curr.kind == xtkTagOpen:
    p.advance() # consume opening tag
    if p.curr.kind == xtkSelfClosing:
      v = ""
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance() # consume the '>' after tag name
    # Read text content
    v = readElementContent(p)
    # Consume closing tag
    skipWhitespaceText(p)
    if p.curr.kind == xtkTagClose:
      p.advance()
  else:
    v = p.curr.value
    p.advance()

proc parseHook*(p: var XmlParser, v: var bool) =
  ## Parse an XML element's text content into a bool
  if p.curr.kind == xtkTagOpen:
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      v = false
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
    let text = readElementContent(p)
    v = text.parseBool()
    skipWhitespaceText(p)
    if p.curr.kind == xtkTagClose:
      p.advance()
  else:
    v = p.curr.value.parseBool()
    p.advance()

proc parseHook*[T: float|float32|float64](p: var XmlParser, v: var T) =
  if p.curr.kind == xtkTagOpen:
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      v = T(0)
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
    let text = readElementContent(p)
    v = text.parseFloat()
    skipWhitespaceText(p)
    if p.curr.kind == xtkTagClose:
      p.advance()
  else:
    v = p.curr.value.parseFloat()
    p.advance()

proc parseHook*[T: Integers](p: var XmlParser, v: var T) =
  if p.curr.kind == xtkTagOpen:
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      v = T(0)
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
    let text = readElementContent(p)
    v = cast[T](text.parseInt())
    skipWhitespaceText(p)
    if p.curr.kind == xtkTagClose:
      p.advance()
  else:
    v = cast[T](p.curr.value.parseInt())
    p.advance()

proc parseHook*[T: enum](p: var XmlParser, v: var T) =
  if p.curr.kind == xtkTagOpen:
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      p.error("Cannot parse enum from self-closing element")
    if p.curr.kind == xtkEndTagClose:
      p.advance() # consume the '>' after tag name
    let text = readElementContent(p)
    try:
      v = strutils.parseEnum[T](text)
    except ValueError:
      p.error("Cannot parse `" & text & "` as " & $T)
    skipWhitespaceText(p)
    if p.curr.kind == xtkTagClose:
      p.advance()
  elif p.curr.kind == xtkText:
    try:
      v = strutils.parseEnum[T](p.curr.value)
    except ValueError:
      p.error("Cannot parse `" & p.curr.value & "` as " & $T)
    p.advance()
  else:
    p.error(unexpectedTokenExpected % [$p.curr.kind, "text or element"])

proc parseHook*[T: distinct](p: var XmlParser, v: var T) =
  var tmp: T.distinctBase
  p.parseHook(tmp)
  v = T(tmp)

proc parseHook*[T](p: var XmlParser, v: var Option[T]) =
  if p.curr.kind == xtkTagOpen:
    # Check for self-closing (empty → none)
    let savedTag = p.curr.tag
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      v = none(T)
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
      # Check if this is immediately followed by a close tag (empty element)
      if p.curr.kind == xtkTagClose and p.curr.tag == savedTag:
        v = none(T)
        p.advance()
        return
    # Has content - parse as some
    var tmp: T
    p.parseHook(tmp)
    # Consume closing tag if present
    skipWhitespaceText(p)
    if p.curr.kind == xtkTagClose:
      p.advance()
    v = some(tmp)
  elif p.curr.kind == xtkText:
    var tmp: T
    p.parseHook(tmp)
    v = some(tmp)
  else:
    v = none(T)

proc parseHook*[T](p: var XmlParser, v: var set[T]) =
  ## Parse XML element's children into a set
  if p.curr.kind == xtkTagOpen:
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
      # Don't return - continue to parse children
    while p.curr.kind != xtkTagClose:
      if p.curr.kind == xtkEof:
        p.error(errorEndOfFile % "set")
      if p.curr.kind == xtkTagOpen:
        var item: T
        p.parseHook(item)
        v.incl(item)
      else:
        p.advance()
    p.advance()
  else:
    p.error(unexpectedTokenExpected % [$p.curr.kind, $xtkTagOpen])

proc parseHook*[T](p: var XmlParser, v: var seq[T]) =
  ## Parse XML elements into a sequence.
  ## Expects repeated child elements or a container element with repeated children.
  if p.curr.kind == xtkTagOpen:
    let containerTag = p.curr.tag
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
      # Don't return - continue to parse children
    while true:
      if p.curr.kind == xtkTagClose:
        if p.curr.tag == containerTag:
          p.advance()
          break
        p.advance()
        continue
      if p.curr.kind == xtkEof:
        p.error(errorEndOfFile % "sequence")
      if p.curr.kind == xtkTagOpen:
        var item: T
        p.parseHook(item)
        v.add(item)
      elif p.curr.kind == xtkText:
        # Text content in a container - try to parse as item
        # Only skip whitespace
        if not isWhitespaceOnly(p.curr.value):
          var item: T
          p.parseHook(item)
          v.add(item)
        else:
          p.advance()
      else:
        p.advance()
  elif p.curr.kind == xtkText:
    # For root-level seq: text before first element
    var item: T
    p.parseHook(item)
    v.add(item)
  else:
    p.error(unexpectedTokenExpected % [$p.curr.kind, $xtkTagOpen])

proc parseHook*[N, T](p: var XmlParser, v: var array[N, T]) =
  var idx = 0
  if p.curr.kind == xtkTagOpen:
    let containerTag = p.curr.tag
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
      # Don't return - continue to parse children
    while true:
      if p.curr.kind == xtkTagClose:
        if p.curr.tag == containerTag:
          p.advance()
          break
        p.advance()
        continue
      if p.curr.kind == xtkEof:
        p.error(errorEndOfFile % "array")
      if idx >= v.len:
        p.error("Array overflow: more items than " & $v.len)
      if p.curr.kind == xtkTagOpen:
        var item: T
        p.parseHook(item)
        v[idx] = item
        inc idx
      else:
        p.advance()
  else:
    p.error(unexpectedTokenExpected % [$p.curr.kind, $xtkTagOpen])

proc parseHook*[T: tuple](p: var XmlParser, v: var T) =
  if p.curr.kind == xtkTagOpen:
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
      return
    when T.isNamedTuple():
      while p.curr.kind != xtkTagClose:
        if p.curr.kind == xtkEof:
          p.error(errorEndOfFile % "tuple")
        if p.curr.kind == xtkTagOpen:
          let childTag = p.curr.tag
          var matched = false
          for k, field in v.fieldPairs:
            if k == childTag:
              matched = true
              p.parseHook(field)
              break
          if not matched:
            skipValue(p)
        else:
          p.advance()
      p.advance()
    else:
      p.error("Cannot parse unnamed tuple from XML")

proc parseHook*[K: string, V](p: var XmlParser, v: var AnyTable[K, V]) =
  when v is TableRef[K, V] or v is OrderedTableRef[K, V]:
    if p.curr.kind == xtkTagOpen:
      p.advance()
      if p.curr.kind == xtkSelfClosing:
        p.advance()
        return
      if p.curr.kind == xtkEndTagClose:
        p.advance()
        # Don't return - continue to parse children
      when v is TableRef[K, V]:
        if v.isNil: v = newTable[K, V]() else: v[].clear()
      else:
        if v.isNil: v = newOrderedTable[K, V]() else: v[].clear()
      while p.curr.kind != xtkTagClose:
        if p.curr.kind == xtkEof:
          p.error(errorEndOfFile % "table")
        if p.curr.kind == xtkTagOpen:
          let key = p.curr.tag
          var item: V
          p.parseHook(item)
          v[key] = item
        else:
          p.advance()
      p.advance()
  else:
    if p.curr.kind == xtkTagOpen:
      p.advance()
      if p.curr.kind == xtkSelfClosing:
        p.advance()
        return
      if p.curr.kind == xtkEndTagClose:
        p.advance()
        # Don't return - continue to parse children
      when v is Table[K, V]:
        v = initTable[K, V]()
      else:
        v = initOrderedTable[K, V]()
      while p.curr.kind != xtkTagClose:
        if p.curr.kind == xtkEof:
          p.error(errorEndOfFile % "table")
        if p.curr.kind == xtkTagOpen:
          let key = p.curr.tag
          var item: V
          p.parseHook(item)
          v[key] = item
        else:
          p.advance()
      p.advance()

proc parseHook*[T](p: var XmlParser, v: var CritBitTree[T]) =
  if p.curr.kind == xtkTagOpen:
    p.advance()
    if p.curr.kind == xtkSelfClosing:
      p.advance()
      return
    if p.curr.kind == xtkEndTagClose:
      p.advance()
      # Don't return - continue to parse children
    when compiles(v.clear()):
      v.clear()
    while p.curr.kind != xtkTagClose:
      if p.curr.kind == xtkEof:
        p.error(errorEndOfFile % "CritBitTree")
      if p.curr.kind == xtkTagOpen:
        let key = p.curr.tag
        var item: T
        p.parseHook(item)
        v[key] = item
      else:
        p.advance()
      p.advance()

macro copyFieldsBeforeRecCase(dst, src: typed): untyped =
  # Copy fields declared before `nnkRecCase` (shared fields in variant objects).
  var typ = dst.getTypeImpl()
  while typ.kind != nnkObjectTy:
    typ = typ[0].getTypeImpl()

  let recList = typ[nnkRecList]
  result = newStmtList()

  for n in recList:
    if n.kind == nnkRecCase:
      break
    case n.kind
    of nnkIdentDefs:
      for i in 0 ..< n.len - 2:
        let field = n[i]
        result.add quote do:
          `dst`.`field` = `src`.`field`
    of nnkSym:
      let field = n
      result.add quote do:
        `dst`.`field` = `src`.`field`
    else:
      discard

proc parseObjectBody[T, R](p: var XmlParser, v: var T, renameVal: R, containerTag: string) =
  ## Parse attributes and child elements of `containerTag`.
  ## The opening tag has already been consumed.
  # Parse attributes into fields (name `=` value triples)
  var seenAttrs: seq[string] = @[]
  while p.curr.kind == xtkAttributeName:
    let attrName = p.curr.value
    var wireKey = attrName
    when compiles(renameHook(renameVal, wireKey)):
      renameHook(renameVal, wireKey)
    p.advance()
    if p.curr.kind != xtkEquals:
      p.error("Expected `=` after attribute `" & attrName & "`")
    p.advance()
    if p.curr.kind != xtkAttributeValue:
      p.error("Expected value for attribute `" & attrName & "`")
    let attrValue = p.curr.value
    p.advance()
    # Duplicate attributes violate well-formedness (§3.1)
    if wireKey in seenAttrs:
      p.error("Duplicate attribute `" & attrName & "`")
    seenAttrs.add(wireKey)

    # Match attribute name to field
    for objField, objVal in v.fieldPairs:
      if wireKey == objField:
        # variant discriminator handling: initialize correct branch early
        when isObjectVariant(v):
          if wireKey == discriminatorFieldName(v):
            var d: type(discriminatorField(v))
            when d is string:
              d = attrValue
            elif d is enum:
              d = strutils.parseEnum[type(discriminatorField(v))](attrValue)
            elif d is Integers:
              d = cast[type(discriminatorField(v))](attrValue.parseInt())
            let prev = v
            new(v, d)
            copyFieldsBeforeRecCase(v, prev)
            break
        when objVal is string:
          objVal = attrValue
        elif objVal is bool:
          objVal = attrValue.parseBool()
        elif objVal is int or objVal is int64:
          objVal = attrValue.parseInt()
        elif objVal is float32 or objVal is float64:
          objVal = attrValue.parseFloat()
        elif objVal is enum:
          objVal = strutils.parseEnum[type(objVal)](attrValue)
        else:
          discard # can't parse complex types from attributes
        break
    # Unknown attributes are skipped

  # Check for self-closing tag after attributes
  if p.curr.kind == xtkSelfClosing:
    p.advance()
    return

  if p.curr.kind != xtkEndTagClose:
    p.error(unexpectedTokenExpected % [$p.curr.kind, "'/>' or '>'"])
  p.advance()

  # Parse child elements into fields
  while p.curr.kind != xtkTagClose:
    if p.curr.kind == xtkEof:
      p.error(errorEndOfFile % "object")

    case p.curr.kind
    of xtkTagOpen:
      let childTag = p.curr.tag
      var wireKey = childTag
      when compiles(renameHook(renameVal, wireKey)):
        renameHook(renameVal, wireKey)

      # Match child tag to field
      var matched = false
      for objField, objVal in v.fieldPairs:
        if wireKey == objField:
          matched = true
          p.currentField = some(objField)
          when compiles(p.parseHook(objVal)):
            when objVal is seq:
              if p.seqItemMode():
                # Repeated sibling elements are items themselves,
                # e.g. `<game><rom/><rom/></game>` with `rom: seq[Rom]`
                while p.curr.kind == xtkTagOpen and p.curr.tag == childTag:
                  var extraItem: typeof(objVal[0])
                  p.parseHook(extraItem)
                  objVal.add(extraItem)
              else:
                p.parseHook(objVal) # wrapper container, e.g. `<friends>`
            else:
              p.parseHook(objVal)
          else:
            var tmp: type(objVal)
            p.parseHook(tmp)
            when compiles(objVal = tmp):
              objVal = tmp
            else:
              p.error("Field `" & objField & "` is immutable")
          break

      if not matched:
        skipValue(p)

    of xtkText:
      # Text content in object: skip whitespace, error on non-whitespace
      if isWhitespaceOnly(p.curr.value):
        p.advance()
      else:
        p.advance() # skip non-whitespace text (mixed content ignored)

    of xtkComment:
      p.advance() # skip comments
    of xtkCdata:
      p.advance() # skip CDATA in object context
    of xtkProlog:
      discard p.checkPi(p.curr, false) # skip PIs, reject reserved targets
      p.advance()
    of xtkDoctype:
      p.error("DOCTYPE declaration is only allowed in the prolog")
    else:
      p.error(unexpectedToken % [$p.curr.kind])

  # Validate closing tag name
  if p.curr.kind == xtkTagClose:
    if p.curr.tag != containerTag:
      p.error("Mismatched closing tag: expected `</" & containerTag & ">`, got `</" & p.curr.tag & ">`")
  p.advance() # consume closing tag

proc parseObjectHook[T, R](p: var XmlParser, v: var T, renameVal: R) =
  ## Shared object parsing with tag name from current element.
  if p.curr.kind != xtkTagOpen:
    p.error(unexpectedTokenExpected % [$p.curr.kind, $xtkTagOpen])

  let containerTag = p.curr.tag
  p.advance() # consume opening tag
  parseObjectBody(p, v, renameVal, containerTag)

proc parseHook*[T: object](p: var XmlParser, v: var T) =
  parseObjectHook(p, v, v)

proc parseHook*[T: ref object](p: var XmlParser, v: var T) =
  if p.curr.kind == xtkTagOpen:
    let containerTag = p.curr.tag
    p.advance() # consume opening tag
    if p.curr.kind == xtkSelfClosing:
      v = nil
      p.advance()
      return
    if v.isNil:
      new(v)
    parseObjectBody(p, v[], v, containerTag)
  elif p.curr.kind == xtkText and p.curr.value == "null":
    v = nil
    p.advance()
  else:
    p.error(unexpectedTokenExpected % [$p.curr.kind, $xtkTagOpen])

proc parseHook*(p: var XmlParser, v: var XmlNode) =
  ## Build a DOM tree from XML tokens
  case p.curr.kind
  of xtkTagOpen:
    let tag = p.curr.tag
    var elem = XmlNode(kind: xnElement, tag: tag, attrs: initOrderedTable[string, string](), children: @[])
    p.advance() # consume opening tag

    # Parse attributes (name `=` value triples)
    while p.curr.kind == xtkAttributeName:
      let attrName = p.curr.value
      p.advance()
      if p.curr.kind != xtkEquals:
        p.error("Expected `=` after attribute `" & attrName & "`")
      p.advance()
      if p.curr.kind != xtkAttributeValue:
        p.error("Expected value for attribute `" & attrName & "`")
      let attrValue = p.curr.value
      p.advance()
      # Duplicate attributes violate well-formedness (§3.1)
      if attrName in elem.attrs:
        p.error("Duplicate attribute `" & attrName & "`")
      elem.attrs[attrName] = attrValue

    if p.curr.kind == xtkSelfClosing:
      p.advance()
      v = elem
      return

    if p.curr.kind != xtkEndTagClose:
      p.error(unexpectedTokenExpected % [$p.curr.kind, "'/>' or '>'"])
    p.advance()

    # Parse children
    while true:
      if p.curr.kind == xtkEof:
        p.error(errorEndOfFile % "element")
      if p.curr.kind == xtkTagClose:
        if p.curr.tag == tag:
          p.advance()
          break
        if p.options != nil and p.options.policy == xpStrict:
          p.error("Mismatched closing tag: expected `</" & tag &
            ">`, got `</" & p.curr.tag & ">`")
        p.advance()
        continue

      case p.curr.kind
      of xtkTagOpen:
        var child: XmlNode
        p.parseHook(child)
        elem.children.add(child)
      of xtkText:
        elem.children.add(XmlNode(kind: xnText, text: p.curr.value))
        p.advance()
      of xtkCdata:
        elem.children.add(XmlNode(kind: xnCdata, cdata: p.curr.value))
        p.advance()
      of xtkComment:
        if p.options == nil or p.options.preserveComments:
          elem.children.add(XmlNode(kind: xnComment, comment: p.curr.value))
        p.advance()
      of xtkProlog:
        discard p.checkPi(p.curr, false)
        elem.children.add(XmlNode(kind: xnProlog, prolog: p.curr.value))
        p.advance()
      of xtkDoctype:
        p.error("DOCTYPE declaration is only allowed in the prolog")
      else:
        p.error(unexpectedToken % [$p.curr.kind])

    v = elem
  of xtkText:
    v = XmlNode(kind: xnText, text: p.curr.value)
    p.advance()
  of xtkComment:
    v = XmlNode(kind: xnComment, comment: p.curr.value)
    p.advance()
  of xtkCdata:
    v = XmlNode(kind: xnCdata, cdata: p.curr.value)
    p.advance()
  of xtkProlog:
    v = XmlNode(kind: xnProlog, prolog: p.curr.value)
    p.advance()
  of xtkDoctype:
    v = XmlNode(kind: xnDoctype, doctype: p.curr.value)
    p.advance()
  else:
    p.error(unexpectedToken % [$p.curr.kind])

# ---------------------------------------------------------------------------
# DOM constructors and accessors
# ---------------------------------------------------------------------------

proc newXmlElement*(tag: string): XmlNode =
  XmlNode(kind: xnElement, tag: tag, attrs: initOrderedTable[string, string](), children: @[])

proc newXmlText*(text: string): XmlNode =
  XmlNode(kind: xnText, text: text)

proc newXmlComment*(comment: string): XmlNode =
  XmlNode(kind: xnComment, comment: comment)

proc newXmlCdata*(cdata: string): XmlNode =
  XmlNode(kind: xnCdata, cdata: cdata)

proc newXmlProlog*(prolog: string): XmlNode =
  XmlNode(kind: xnProlog, prolog: prolog)

proc newXmlDoctype*(doctype: string): XmlNode =
  XmlNode(kind: xnDoctype, doctype: doctype)

proc addAttr*(elem: XmlNode, key, value: string) =
  ## Add an attribute to an element node
  elem.attrs[key] = value

proc addChild*(elem: XmlNode, child: XmlNode) =
  ## Add a child node to an element node
  elem.children.add(child)

proc `[]`*(elem: XmlNode, tag: string): XmlNode =
  ## Get the first child element with the given tag
  for child in elem.children:
    if child.kind == xnElement and child.tag == tag:
      return child
  nil

proc `[]`*(elem: XmlNode, index: int): XmlNode =
  ## Get the child at the given index
  elem.children[index]

proc len*(elem: XmlNode): int =
  ## Get the number of children
  elem.children.len

iterator items*(elem: XmlNode): XmlNode =
  ## Yield each child of an element node.
  ## `for child in elem` resolves to this iterator.
  for child in elem.children:
    yield child

iterator pairs*(elem: XmlNode): (int, XmlNode) =
  ## Yield `(index, child)` for each child of an element node.
  ## `for i, child in elem` resolves to this iterator.
  for i, child in elem.children:
    yield (i, child)

proc getStr*(node: XmlNode): string =
  ## Get text value or "" if not a text node
  if node != nil and node.kind == xnText:
    result = node.text

proc getAttr*(elem: XmlNode, key: string): string =
  ## Get an attribute value or "" if not present
  elem.attrs.getOrDefault(key)

proc `$`*(node: XmlNode): string =
  ## Convert a XmlNode to its XML string representation
  result.dumpHook(node)

# ---------------------------------------------------------------------------
# XML Parsing to Nim Objects
# ---------------------------------------------------------------------------

proc initParser(lexer: XmlLexer): XmlParser =
  result = XmlParser(lexer: lexer)
  result.curr = result.nextToken()
  result.next = result.nextToken()

proc nextToken(p: var XmlParser): XmlToken =
  p.lexer.nextToken()

proc parseXml[T: object|ref object](parser: var XmlParser, v: var T) =
  case parser.curr.kind
  of xtkTagOpen:
    parser.parseHook(v)
  else:
    parser.error(unexpectedToken % [$parser.curr.kind])

proc parseXml(parser: var XmlParser, v: var bool) =
  parser.parseHook(v)

proc parseXml(parser: var XmlParser, v: var string) =
  parser.parseHook(v)

proc parseXml[T: SomeInteger](parser: var XmlParser, v: var T) =
  parser.parseHook(v)

proc parseXml[T: SomeFloat](parser: var XmlParser, v: var T) =
  parser.parseHook(v)

proc parseXml(parser: var XmlParser, v: var XmlNode) =
  parser.parseHook(v)

proc parseXmlRoot(parser: var XmlParser, v: var XmlNode) =
  ## Parse a full XML document: prolog, exactly one root element,
  ## then only Misc (`document ::= prolog element Misc*`).
  parser.skipProlog()
  if parser.curr.kind != xtkTagOpen:
    if parser.curr.kind == xtkEof:
      parser.error("Missing root element (empty document)")
    parser.error("Missing root element, found " & $parser.curr.kind)
  parser.parseHook(v)
  parser.checkEpilogue()

macro fromXmlMacro(x: typed, str: typed): untyped =
  var t = x.getTypeInst()[1]
  var
    blockStmtList = newStmtList()
    blockStmtId = genSym(nskLabel, "openparserXml")
  add blockStmtList, quote do:
    var
      tmp: `t`
      parser = XmlParser(lexer: newXmlLexer(`str`))
    parser.curr = parser.nextToken()
    parser.next = parser.nextToken()
    parser.skipProlog()
    parser.parseXml(tmp)
    parser.checkEpilogue()
    ensureMove(tmp)
  var blockStmt = newBlockStmt(blockStmtId, blockStmtList)
  result = newStmtList().add(blockStmt)

proc fromXml*[T](s: string, t: typedesc[T]): T =
  ## Parse XML string into a Nim object or type `T`
  when t is XmlNode:
    var parser = XmlParser(lexer: newXmlLexer(s))
    parser.curr = parser.nextToken()
    parser.next = parser.nextToken()
    var result: XmlNode
    parser.parseXmlRoot(result)
    result
  else:
    fromXmlMacro(t, s)

proc fromXml*(s: string, opts: XmlOptions = nil): XmlNode =
  ## Parse XML string into a DOM tree
  var parser = XmlParser(lexer: newXmlLexer(s), options: opts)
  parser.curr = parser.nextToken()
  parser.next = parser.nextToken()
  var res: XmlNode
  parser.parseXmlRoot(res)
  res

proc fromXml*(mapped: MemFile, opts: XmlOptions = nil): XmlNode =
  ## Parse XML from a memory-mapped file
  var parser = XmlParser(lexer: newXmlLexer(mapped.mem, mapped.size),
    options: opts)
  parser.curr = parser.nextToken()
  parser.next = parser.nextToken()
  var res: XmlNode
  parser.parseXmlRoot(res)
  res

proc fromXml*(buf: pointer, len: int, opts: XmlOptions = nil): XmlNode =
  ## Parse XML from a borrowed buffer (no copy). The caller must keep
  ## the buffer alive for the duration of the call; the returned DOM
  ## owns its strings and outlives the buffer.
  if buf == nil or len <= 0:
    raise newException(OpenParserXmlError, "empty XML buffer")
  var parser = XmlParser(lexer: newXmlLexer(buf, len), options: opts)
  parser.curr = parser.nextToken()
  parser.next = parser.nextToken()
  var res: XmlNode
  parser.parseXmlRoot(res)
  res

proc fromXml*[T](mapped: MemFile, t: typedesc[T]): T =
  ## Parse XML from a memory-mapped file into type `T`
  var parser = XmlParser(lexer: newXmlLexer(mapped.mem, mapped.size))
  parser.curr = parser.nextToken()
  parser.next = parser.nextToken()
  when t is XmlNode:
    var result: XmlNode
    parser.parseXmlRoot(result)
    result
  else:
    var tmp: t
    parser.skipProlog()
    parser.parseXml(tmp)
    parser.checkEpilogue()
    tmp

proc fromXmlFile*(filename: string, opts: XmlOptions = nil): XmlNode =
  ## Parse XML from a file on disk using memory-mapped I/O
  var mf = memfiles.open(filename, fmRead)
  defer: mf.close()
  fromXml(mf, opts)

proc fromXmlFile*[T](filename: string, t: typedesc[T]): T =
  ## Parse XML from a file on disk into type `T`
  var mf = memfiles.open(filename, fmRead)
  defer: mf.close()
  fromXml(mf, t)

proc toXml*[T](v: T, opts: XmlOptions = nil): string =
  ## Convert a Nim object to its XML string representation
  var s = ""
  let tag = if opts != nil and opts.rootTag.len > 0: opts.rootTag else: name(type(v))
  dumpHook(s, v, v, tag)
  result = s

proc toXml*(v: XmlNode, opts: XmlOptions = nil): string =
  ## Convert a XmlNode to its XML string representation
  result.dumpHook(v)

proc toXmlNode*[T](v: T): XmlNode =
  ## Convert a Nim value to an XmlNode
  var s = ""
  let tag = name(type(v))
  dumpHook(s, v, v, tag)
  var parser = XmlParser(lexer: newXmlLexer(s))
  parser.curr = parser.nextToken()
  parser.next = parser.nextToken()
  var node: XmlNode
  parser.parseXmlRoot(node)
  node
