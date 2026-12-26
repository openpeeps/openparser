# A collection of tiny parsers and dumpers
#
# (c) 2026 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/openparser

## This module implements a JSON parser and serializer for Nim language.
## 
## It can convert Nim objects, tables and arrays to JSON strings and vice versa.
## It also provides compile-time options for customizing the serialization process.
## 
## This JSON implementation has a similar API to [pkg/jsony](https://github.com/treeform/jsony)
## but is designed to work with memory-mapped files and provide a more flexible and extensible
## serialization/deserialization mechanism.

import std/[macros, macrocache, json, strutils, options,
        tables, critbits, typetraits, strutils]
when not defined(openparserNoMmap):
  import std/memfiles

import ./private/[types, lexutils]
when not defined(openparserJsonNoSimd) and (defined(amd64) or defined(i386)):
  import ./private/json_simd
export json except JsonParser
## Re-exporting the standard JSON module for JsonNode and related types.
## `JsonParser` is deliberately excluded: this module defines its own
## `JsonParser` (with `curr`/`prev`/`next` tokens), and re-exporting
## std's type of the same name would shadow it in every importer.

type
  JsonOptions* = ref object
    ## Options for JSON serialization
    pretty: bool
      ## Whether to pretty-print the JSON output
    skipFields*: seq[string]
      ## Fields to skip during serialization
    skipNulls: bool
      ## Whether to skip fields that are null
      ## during serialization
    lineDelimited: bool
      ## Whether to output JSON in a line-delimited
      ## format. This is useful for large datasets
      ## where each JSON object is on a new line
    skipDefaults: bool
      ## Whether to skip fields that have default
      ## values during serialization
    skipUnknownFields: bool = true
      ## Whether to ignore unknown fields during
      ## deserialization
    indentSize: int = 0
      # Number of spaces to use for indentation when pretty-printing JSON
    newLine: string = "\n"
      # Newline character(s) to use when pretty-printing JSON
    maxDepth*: int = 0
      ## Maximum nesting depth for objects/arrays.
      ## 0 means no limit. When exceeded during parsing,
      ## an OpenParserJsonError is raised immediately.

  #
  # JSON JsonParser
  #
  JsonTokenKind* = enum
    ## JsonToken kinds for JSON parsing
    jtkEof = "<EOF>"
    jtkLBrace = "{"
    jtkRBrace = "}"
    jtkLBracket = "["
    jtkRBracket = "]"
    jtkComma = ","
    jtkColon = ":"
    jtkString = "<string>"
    jtkNumber = "<number>"
    jtkTrue = "<true>"
    jtkFalse = "<false>"
    jtkNull = "<null>"

  JsonLexer = ref object
    input: string
    data: ptr UncheckedArray[char]
    len: int
    pos: int
    line, col: int
    current: char

  JsonToken* = ref object
    kind*: JsonTokenKind
    value*: string
    line*, col*, pos*: int

  JsonParser* = object
    lexer: JsonLexer
    prev*, curr*, next*: JsonToken
    currentField*: Option[string] # for context-aware parseHooks
      ## The name of the current field being parsed, if applicable. This is set
      ## before calling parseHook for a field value, allowing parseHooks to have
      ## context about which field they are parsing
    options: JsonOptions
    lvl: int # indentation level
    depth: int # current nesting depth for maxDepth enforcement

  OpenParserJsonError* = object of CatchableError

template skippable*() {.pragma.}
template json*(name: static[string]) {.pragma.}
  ## Custom field mapping pragma. Maps a Nim field name to a JSON key.
  ## Example: `name {.json: "username".}: string`
  ## Works both for parsing and dumping. `renameHook` supersedes this pragma.

const
  invalidToken* = "Invalid token `$1`"
  errorEndOfFile* = "Unexpected EOF while parsing `$1`"
  unexpectedToken* = "Unexpected token `$1`"
  unexpectedTokenExpected* = "Got `$1`, expected $2"
  unexpectedChar* = "Unexpected character `$1`"
  errorMaxDepth* = "Maximum nesting depth exceeded"

proc checkMaxDepth(p: var JsonParser) =
  ## Check and enforce maxDepth limit. Raises immediately on violation.
  if p.options != nil and p.options.maxDepth > 0:
    if p.depth > p.options.maxDepth:
      raise newException(OpenParserJsonError, errorMaxDepth)

proc fnv1a*(s: string): uint32 {.inline.} =
  ## FNV-1a hash for compile-time field dispatch.
  result = 2166136261u32
  for c in s:
    result = result xor uint32(c)
    result = result * 16777619u32

proc error*(l: var JsonLexer, msg: string) =
  # Raise a lexer error
  let context = getContext(l)
  raise newException(OpenParserJsonError, ("\n" & context & "\n" & "Error ($1:$2) " % [$l.line, $l.col]) & msg)

proc error*(p: var JsonParser, msg: string) =
  # Prefer current token coordinates over lexer cursor (lookahead-safe).
  var atPos = p.lexer.pos
  var atLine = p.lexer.line
  var atCol = p.lexer.col

  if p.curr != nil:
    atPos = p.curr.pos
    atLine = p.curr.line
    atCol = p.curr.col

  let context = getContext(p.lexer, atPos)
  raise newException(
    OpenParserJsonError,
    ("\n" & context & "\n" & "Error ($1:$2) " % [$atLine, $atCol]) & msg
  )

when not defined(openparserNoMmap):
  proc openReadOnly*(filename: string, allowRemap = false,
                     mapFlags = cint(-1)): MemFile {.inline.} =
    ## Convenience helper for read-only memory-mapped file opening.
    open(filename, mode = fmRead, allowRemap = allowRemap, mapFlags = mapFlags)

  proc isMapped*(m: MemFile): bool {.inline.} =
    ## True when this MemFile currently has a valid mapped region.
    m.mem != nil and m.size > 0

# Forward declarations
proc objectToJson*(v, valImpl: NimNode, opts: JsonOptions = nil): NimNode
proc arrayToJson*(v, valImpl: NimNode, opts: JsonOptions = nil): NimNode

# `{.json: "wireName".}` pragma support
# Compile-time pragma for mapping JSON keys to Nim field names.
# Works for toStaticJson (compile-time dump).
# TODO: Parse-time support requires embedding macros in generic procs.

# `renameHook` is an optional user-defined hook for object
# serialization/deserialization. There is no default: the object dump/parse
# hooks below use `when compiles(renameHook(...))` so that a user-declared
# `proc renameHook*(v: SomeType, fieldName: var string)` (e.g. mapping
# ``_tag`` <-> ``tag``) is picked up at the instantiation site, and objects
# serialize unchanged when no such hook is in scope. The hook receives the
# object being (de)serialized as its first argument and rewrites the field
# key. It is applied in both directions: when parsing (JSON -> Nim) it
# rewrites the incoming JSON key so it matches the object field, and when
# dumping (Nim -> JSON) the same rewrite is applied to the field name before
# it is emitted (declare it as an involution to round-trip).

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
proc dumpHook*(s: var string, v: JsonNode)
proc dumpHook*(s: var string, v: char)

type t[T] = tuple[a: string, b: T]
proc dumpHook*[N, T](s: var string, v: array[N, t[T]])
proc dumpHook*[N, T](s: var string, v: array[N, T])
proc dumpHook*[T](s: var string, v: Option[T])
proc dumpHook*[T](s: var string, v: CritBitTree[T])
proc dumpHook*[T](s: var string, arr: seq[T])

proc toJson*[T](v: T, opts: JsonOptions = nil): string =
  ## Convert a Nim object to its JSON string representation using dump hooks.
  result.dumpHook(v)

macro toStaticJson*(v: typed, opts: static JsonOptions = nil): untyped =
  ## Converts a Nim object to its JSON representation.
  ## 
  ## This macro uses compile-time reflection to inspect the structure of `v` and 
  ## generate code that constructs a JSON string representation of it, mostly at compile time.
  let tInst = v.getTypeInst()
  if tInst.kind == nnkSym and tInst.strVal == "JsonNode":
    return quote do:
      dumpHook(v)
  # retrieve the implementation of typed `v`
  # Use tInst.getImpl() to get full type definition with pragma info
  var valImpl = tInst.getImpl()
  var objName = v.getTypeInst()
  case valImpl.kind:
  of nnkTypeDef:
    let objBody = valImpl[2]
    if objBody.kind == nnkObjectTy:
      return objectToJson(v, objBody, opts)
    elif objBody.kind == nnkRefTy:
      return objectToJson(v, objBody[0], opts)
    else:
      # Fallback to dumpHook for other types
      return quote do:
        var s = ""
        dumpHook(s, `v`)
        s
  of nnkObjectTy:
    return objectToJson(v, valImpl, opts)
  else:
    # Fallback to dumpHook for other types
    return quote do:
      var s = ""
      dumpHook(s, `v`)
      s

#
# Dump Hooks for JSON Serialization
#
proc dumpHook*[T: distinct](s: var string, v: T) =
  var x = cast[T.distinctBase](v)
  s.dumpHook(x)

proc dumpHook*[K: string, V](s: var string, val: AnyTable[K, V]) =
  ## Converts Table/OrderedTable and ref variants to JSON object.
  when val is TableRef[K, V] or val is OrderedTableRef[K, V]:
    if val.isNil:
      s.add("null")
      return

  s.add("{")
  var i = 0

  when val is TableRef[K, V] or val is OrderedTableRef[K, V]:
    for k, item in val[].pairs:
      if i > 0: s.add(",")
      dumpHook(s, k)     # JSON object key (string)
      s.add(":")
      dumpHook(s, item)  # JSON object value
      inc i
  else:
    for k, item in val.pairs:
      if i > 0: s.add(",")
      dumpHook(s, k)     
      s.add(":")
      dumpHook(s, item)
      inc i

  s.add("}")

proc dumpHook*[T](s: var string, val: set[T]) =
  ## Converts a set to a JSON array.
  s.add("[")
  var i = 0
  for item in val:
    if i > 0: s.add(",")
    dumpHook(s, item)
    inc i
  s.add("]")

proc dumpHook*[T](s: var string, arr: seq[T]) = 
  ## Converts a sequence of items to a JSON array string.
  s.add("[")
  for i, item in arr:
    if i > 0: s.add(",") # add comma between items
    s.dumpHook(item)
  s.add("]")

proc dumpHook*(s: var string, val: string) = 
  ## Converts a string to JSON
  s.add(escapeJson(val))

proc dumpHook*(s: var string, val: Integers) = 
  ## Converts int to JSON
  s.add($val)

proc dumpHook*(s: var string, val: float32|float64) = 
  ## Converts float to JSON
  s.add($val)

proc dumpHook*(s: var string, val: bool) = 
  ## Converts a bool to JSON
  s.add($val)

proc dumpHook*[T, R](s: var string, val: T, renameVal: R) =
  ## Shared object dumping. `renameVal` is the value handed to `renameHook` so
  ## that ref objects can name their own type (e.g. a hook declared as
  ## `proc renameHook(v: MyRef, fieldName: var string)`), while plain objects
  ## pass themselves.
  when isObjectVariant(val):
    const discName = discriminatorFieldName(val)

    s.add("{")
    s.add("\"" & discName & "\":")
    dumpHook(s, discriminatorField(val))

    for fieldName, fieldVal in fieldPairs(val):
      if fieldName != discName:
        s.add(",")
        var wireName = fieldName
        when compiles(renameHook(renameVal, wireName)):
          renameHook(renameVal, wireName)
        s.add("\"" & wireName & "\":")
        dumpHook(s, fieldVal)

    s.add("}")
  else:
    s.add("{")
    var i {.used.} = 0
    for fieldName, fieldVal in fieldPairs(val):
      if i > 0: s.add(",")
      var wireName = fieldName
      when compiles(renameHook(renameVal, wireName)):
        renameHook(renameVal, wireName)
      s.add("\"" & wireName & "\":")
      dumpHook(s, fieldVal)
      inc i
    s.add("}")

proc dumpHook*(s: var string, val: object) =
  dumpHook(s, val, val)

proc dumpHook*[T](s: var string, val: ref T) =
  ## Converts a ref JSON by dereferencing it and dumping the contents.
  if val.isNil:
    s.add("null")
  else:
    dumpHook(s, val[], val)

proc dumpHook*(s: var string, val: pointer) =
  ## this is dumb for now. we can add a custom `dumpPtrHook` later
  ## to allow devs to specify how pointer value should be represented in JSON
  ## most probably the `dumpPtrHook` should provide a third arg for the pointer's type
  ## so we can try to cast it to some known type and dump it accordingly.
  if val == nil:
    s.add("null")
  else:
    s.add("\"pointer<0x" & $cast[uint](val) & ">\"")

proc dumpHook*(s: var string, v: enum) =
  ## Converts an enum to JSON
  s.add("\"" & $v & "\"")

proc dumpHook*(s: var string, val: tuple) = 
  ## Converts a tuple to JSON Object
  s.add("{")
  var i = 0
  var tupleKeys: seq[string]
  for k, v in val.fieldPairs:
    tupleKeys.add(k) # kinda hacky but works
  for k, v in val.fieldPairs:
    s.add("\"" & k & "\":")
    dumpHook(s, v)
    if i > 0 and k != tupleKeys[^1]:
      s.add(",") # add comma between fields
    inc i
  s.add("}")

proc dumpHook*(s: var string, v: JsonNode) =
  ## Converts a JsonNode to its JSON string representation.
  if v == nil:
    s.add("null")
    return
  case v.kind
  of JObject:
    s.add("{")
    var i = 0
    for k, item in v.fields:
      if i > 0: s.add(",")
      s.add("\"" & k & "\"") # JSON object key (string)
      s.add(":")
      dumpHook(s, item)  # JSON object value
      inc i
    s.add("}")
  of JArray:
    s.add("[")
    for i, item in v.elems:
      if i > 0: s.add(",") # add comma between items
      dumpHook(s, item)
    s.add("]")
  of JString: dumpHook(s, v.str)
  of JInt:   dumpHook(s, v.num)
  of JFloat: dumpHook(s, v.fnum)
  of JBool:  dumpHook(s, v.bval)
  of JNull:  s.add("null")

proc dumpHook*(s: var string, v: char) =
  ## Converts a char to JSON string (with escaping)
  s.add("\"" & escapeJson($v) & "\"")

proc dumpHook*[N, T](s: var string, v: array[N, t[T]]) = 
  ## Converts an array of tuples to a JSON array of objects, where
  ## each tuple is converted to a JSON object with "a" and "b" fields.
  s.add("[")
  for i, item in v:
    if i > 0: s.add(",") # add comma between items
    s.add("{")
    dumpHook(s, item.a) # convert the "a" field of the tuple to JSON
    s.add(":")
    dumpHook(s, item.b) # convert the "b" field of the tuple to JSON
    s.add("}")
  s.add("]")

proc dumpHook*[N, T](s: var string, v: array[N, T]) =
  ## Converts an array to a JSON array by dumping each element using dumpHook
  s.add("[")
  for i, item in v:
    if i > 0: s.add(",") # add comma between items
    dumpHook(s, item) # convert each item to JSON
  s.add("]")

proc dumpHook*[T](s: var string, v: Option[T]) =
  ## Converts an Option[T] to JSON, where None is represented as null
  if v.isSome:
    dumpHook(s, v.get())
  else:
    s.add("null")

proc dumpHook*[T](s: var string, v: CritBitTree[T]) =
  ## Converts a CritBitTree to a JSON object where keys are strings
  ## and values are dumped using dumpHook
  s.add("{")
  var i = 0
  for key, item in v:
    if i > 0: s.add(",") # add comma between items
    dumpHook(s, key) # convert the key to JSON string
    s.add(":")
    dumpHook(s, item) # convert the value to JSON
    inc i
  s.add("}")

proc objectToJson*(v, valImpl: NimNode, opts: JsonOptions = nil): NimNode =
  var hasRecCase = false
  for field in valImpl[2]:
    if field.kind == nnkRecCase:
      hasRecCase = true
      break

  if hasRecCase:
    # Variant objects: use runtime dumpHook path (handles discriminator + active branch)
    result = quote do:
      block:
        var s = ""
        dumpHook(s, `v`)
        s
    return

  let strObj = newStmtList()
  var i = 0
  let res = genSym(nskVar, "res")
  for field in valImpl[2]:
    case field.kind
    of nnkSym:
      let fieldName = field.strVal
      if opts != nil:
        if opts.skipFields.len > 0 and opts.skipFields.contains(fieldName):
          inc i
          continue
      if i != 0:
        strObj.add(newCall(ident"add", res, newLit(",")))
      let wireNameLit =
        if field.hasCustomPragma(json):
          field.getCustomPragmaVal(json)
        else:
          newLit(fieldName)
      let wireName = genSym(nskVar, "wireName")
      strObj.add quote do:
        var `wireName` = `wireNameLit`
        when compiles(renameHook(`v`, `wireName`)):
          renameHook(`v`, `wireName`)
        `res`.add("\"" & `wireName` & "\":")
      strObj.add(
        nnkWhenStmt.newTree(
          nnkElifBranch.newTree(
            nnkCall.newTree(
              ident("compiles"),
              newCall(ident("dumpHook"), res, newDotExpr(v, ident(fieldName)))
            ),
            newCall(ident("dumpHook"), res, newDotExpr(v, ident(fieldName)))
          )
        )
      )
      inc i
    of nnkIdentDefs:
      # May contain multiple field names (e.g. a*, b: int) plus type and default val
      for idx in 0 ..< field.len - 2:
        let nameNode = field[idx]
        var actualNameNode: NimNode
        var pragmaNode: NimNode = nil
        case nameNode.kind
        of nnkPostfix:
          actualNameNode = nameNode[1]
        of nnkPragmaExpr:
          let inner = nameNode[0]
          case inner.kind
          of nnkPostfix: actualNameNode = inner[1]
          else: actualNameNode = inner
          pragmaNode = nameNode[1]
        of nnkIdent, nnkSym:
          actualNameNode = nameNode
        else:
          continue
        if actualNameNode.kind notin {nnkIdent, nnkSym}:
          continue
        let fieldName = actualNameNode.strVal
        if fieldName.len == 0:
          continue
        if opts != nil:
          if opts.skipFields.len > 0 and opts.skipFields.contains(fieldName):
            inc i
            continue
        if i != 0:
          strObj.add(newCall(ident"add", res, newLit(",")))
        var wireNameLit = newLit(fieldName)
        if pragmaNode != nil and pragmaNode.kind == nnkPragma:
          for pragmaChild in pragmaNode:
            if pragmaChild.kind in {nnkCall, nnkExprColonExpr}:
              let pragmaName = pragmaChild[0]
              let pName = if pragmaName.kind == nnkSym: pragmaName.strVal else: $pragmaName
              if pName == "json":
                # pragma value may be StrLit
                wireNameLit = pragmaChild[1]
        let wireName = genSym(nskVar, "wireName")
        strObj.add quote do:
          var `wireName` = `wireNameLit`
          when compiles(renameHook(`v`, `wireName`)):
            renameHook(`v`, `wireName`)
          `res`.add("\"" & `wireName` & "\":")
        strObj.add(
          nnkWhenStmt.newTree(
            nnkElifBranch.newTree(
              nnkCall.newTree(
                ident("compiles"),
                newCall(ident("dumpHook"), res, newDotExpr(v, ident(fieldName)))
              ),
              newCall(ident("dumpHook"), res, newDotExpr(v, ident(fieldName)))
            )
          )
        )
        inc i
    of nnkRecCase:
      discard
    else:
      discard

  let objectSerialization = genSym(nskLabel, "objectSerialization")
  result = newStmtList()
  result.add quote do:
    block `objectSerialization`:
      var `res` = "{"
      `strObj`
      `res`.add("}")
      `res`

proc arrayToJson*(v, valImpl: NimNode, opts: JsonOptions = nil): NimNode =
  ## Converts a Nim array or sequence to its JSON representation.
  var strArrayItems = newStmtList()
  var blockLabel = genSym(nskLabel, "VoodooArraySerialization")
  result = newStmtList()
  result.add quote do:
    block `blockLabel`:
      var str: string
      str.add("[")
      if `v`.len > 0:
        dumpHook(str, `v`[0]) # first item without comma
        for i, item in `v`[1..^1]:
          str.add(",")
          dumpHook(str, item)
      str.add("]")
      move(str) # return the JSON string

#
# JsonLexer API
#
proc `$`(tk: JsonToken): string =
  ## Convert JsonToken to string
  result = "TOKEN<kind: " & $tk.kind & 
           (if tk.value.len > 0: ", value:" & tk.value else: "") & 
           ", line:" & $tk.line & ", col:" & $tk.col & ">"

proc nextToken(parser: var JsonParser): JsonToken {.discardable.}

proc newJsonLexer(input: string): JsonLexer =
  result = JsonLexer(input: input, data: nil, len: input.len, pos: 0, line: 1, col: 1)
  result.current = result.charAt(0)

proc newJsonLexer(mem: pointer, size: int): JsonLexer =
  result = JsonLexer(data: cast[ptr UncheckedArray[char]](mem), len: size, pos: 0, line: 1, col: 1)
  result.current = result.charAt(0)

proc matchKeyword(l: var JsonLexer, kw: string): bool =
  if l.pos + kw.len > l.len: return false
  for i, c in kw:
    if l.charAt(l.pos + i) != c:
      return false
  for _ in 0..<kw.len:
    advance(l)
  result = true

proc readString(l: var JsonLexer): string =
  when not defined(openparserJsonNoSimd) and (defined(amd64) or defined(i386)):
    result = newStringOfCap(64)
    let buf = if l.data != nil: l.data else: cast[ptr UncheckedArray[char]](unsafeAddr l.input[0])
    while true:
      let found = scanStringEnd(cast[ptr char](buf), l.pos, l.len)
      if found < 0:
        l.error(errorEndOfFile % "string")
      let copyLen = found - l.pos
      if copyLen > 0:
        let oldLen = result.len
        result.setLen(oldLen + copyLen)
        copyMem(addr result[oldLen], addr buf[l.pos], copyLen)
        l.col += copyLen
        l.pos = found
      l.current = buf[l.pos]
      case l.current
      of '\0':
        l.error(errorEndOfFile % "string")
      of '"':
        l.advance()
        break
      of '\\':
        l.advance()
        case l.current
        of '"', '\\', '/':
          result.add(l.current)
        of 'b': result.add('\b')
        of 'f': result.add('\f')
        of 'n': result.add('\n')
        of 'r': result.add('\r')
        of 't': result.add('\t')
        of 'u':
          result.add("\\u")
          for _ in 0..<4:
            l.advance()
            if l.current notin {'0'..'9', 'a'..'f', 'A'..'F'}:
              l.error("Invalid unicode escape sequence")
            result.add(l.current)
        else:
          l.error("Invalid escape sequence `\\" & $l.current & "`")
        l.advance()
      of '\n', '\r':
        l.error("Unescaped newline in string")
      else:
        l.error("scanner invariant broken")
  else:
    result = ""
    while true:
      case l.current
      of '\0':
        l.error(errorEndOfFile % "string")
      of '"':
        advance(l) # consume closing quote
        break
      of '\\':
        advance(l) # move to escape code
        case l.current
        of '"', '\\', '/':
          result.add(l.current)
        of 'b':
          result.add('\b')
        of 'f':
          result.add('\f')
        of 'n':
          result.add('\n')
        of 'r':
          result.add('\r')
        of 't':
          result.add('\t')
        of 'u':
          # keep \uXXXX as-is for now (prevents tokenizer breakage)
          result.add("\\u")
          for _ in 0..<4:
            advance(l)
            if l.current notin {'0'..'9', 'a'..'f', 'A'..'F'}:
              l.error("Invalid unicode escape sequence")
            result.add(l.current)
        else:
          l.error("Invalid escape sequence `\\" & $l.current & "`")
        advance(l) # move past escape code (or last hex digit for \uXXXX)
      of '\n', '\r':
        l.error("Unescaped newline in string")
      else:
        result.add(l.current)
        advance(l)

when not defined(openparserJsonNoSimd) and (defined(amd64) or defined(i386)):
  proc skipWhitespace(l: var JsonLexer) =
    let buf = if l.data != nil: l.data else: cast[ptr UncheckedArray[char]](unsafeAddr l.input[0])
    let (nextPos, nlCount, lastNL) = scanWhitespaceRun(cast[ptr char](buf), l.pos, l.len)
    let oldPos = l.pos
    l.pos = nextPos
    l.line += nlCount
    if lastNL >= 0:
      l.col = l.pos - lastNL
    else:
      l.col += l.pos - oldPos
    l.current = l.charAt(l.pos)

proc readNumber(l: var JsonLexer): string =
  result = ""
  if l.current == '-':
    result.add('-')
    advance(l)
  while l.current in {'0'..'9'}:
    result.add(l.current)
    advance(l)
  if l.current == '.':
    result.add('.')
    advance(l)
    while l.current in {'0'..'9'}:
      result.add(l.current)
      advance(l)
  if l.current in {'e', 'E'}:
    # scientific notation
    result.add(l.current)
    advance(l)
    if l.current in {'+', '-'}:
      result.add(l.current)
      advance(l)
    while l.current in {'0'..'9'}:
      result.add(l.current)
      advance(l)

#
# JSON Parsing implementation to Nim objects
#
proc nextToken(parser: var JsonParser): JsonToken =
  # Get the next token from the lexer
  skipWhitespace(parser.lexer)
  result = JsonToken(
    line: parser.lexer.line,
    col: parser.lexer.col,
    pos: parser.lexer.pos
  )
  case parser.lexer.current
  of '\0':
    result.kind = jtkEof
  of '{':
    result.kind = jtkLBrace
    advance(parser.lexer)
  of '}':
    result.kind = jtkRBrace
    advance(parser.lexer)
  of '[':
    result.kind = jtkLBracket
    advance(parser.lexer)
  of ']':
    result.kind = jtkRBracket
    advance(parser.lexer)
  of ',':
    result.kind = jtkComma
    advance(parser.lexer)
  of ':':
    result.kind = jtkColon
    advance(parser.lexer)
  of '"':
    advance(parser.lexer)  # skip the opening quote
    result.kind = jtkString
    result.value = readString(parser.lexer)
  of '0'..'9', '-':
    result.kind = jtkNumber
    result.value = readNumber(parser.lexer)
  of 't':
    if matchKeyword(parser.lexer, "true"):
      result.kind = jtkTrue
    else:
      parser.lexer.error(invalidToken % $parser.lexer.current)
  of 'f':
    if matchKeyword(parser.lexer, "false"):
      result.kind = jtkFalse
    else:
      parser.lexer.error(invalidToken % $parser.lexer.current)
  of 'n':
    if matchKeyword(parser.lexer, "null"):
      result.kind = jtkNull
    else:
      parser.lexer.error(invalidToken % $parser.lexer.current)
  else:
    parser.lexer.error(unexpectedChar % [$parser.lexer.current])

#
# Parse Hooks for JSON Deserialization
#
proc parseHook*(parser: var JsonParser, v: var string)
proc parseHook*[T: float|float32|float64](parser: var JsonParser, v: var T)
proc parseHook*(parser: var JsonParser, v: var bool)
proc parseHook*[T](parser: var JsonParser, v: var seq[T])
proc parseHook*[T: object](parser: var JsonParser, v: var T)
proc parseHook*[T: ref object](parser: var JsonParser, v: var T)
proc parseHook*[T: enum](parser: var JsonParser, v: var T)
proc parseHook*[K: string, V](parser: var JsonParser, v: var AnyTable[K, V])
proc parseHook*[T](parser: var JsonParser, v: var set[T])
proc parseHook*[T: Integers](parser: var JsonParser, v: var T)
proc parseHook*[T: tuple](parser: var JsonParser, v: var T)
proc parseHook*(parser: var JsonParser, v: var JsonNode)
proc parseHook*[T: distinct](parser: var JsonParser, v: var T)
proc parseHook*[T](parser: var JsonParser, v: var Option[T])
proc skipValue*(parser: var JsonParser)

proc advance*(parser: var JsonParser): JsonToken {.discardable.} =
  # Advance to the next token and return it
  parser.prev = parser.curr
  parser.curr = parser.next
  parser.next = parser.nextToken()
  result = parser.curr

proc expectSkip*(parser: var JsonParser, tkind: JsonTokenKind) =
  if parser.curr.kind != tkind:
    if parser.curr.kind == jtkEof:
      parser.error(errorEndOfFile % $tkind)
    else:
      parser.error(unexpectedTokenExpected % [$parser.curr.kind, $tkind])
  else:
    parser.advance()

#
# Skip Values
#
proc skipValue*(parser: var JsonParser) =
  ## Skip the current value in the parser. After returning, `parser.curr`
  ## points at the token *following* the skipped value (a comma or a closing
  ## brace/bracket), so callers can continue with `ensureComma`.
  case parser.curr.kind
  of jtkLBrace:
    # skip object
    inc parser.depth
    checkMaxDepth(parser)
    parser.advance() # consume the opening `{`
    while parser.curr.kind != jtkRBrace:
      parser.advance()            # consume the key
      parser.expectSkip(jtkColon) # consume the key's colon
      skipValue(parser)           # skip the actual value
      if parser.curr.kind == jtkComma:
        parser.advance()
    parser.expectSkip(jtkRBrace)
    dec parser.depth
  of jtkLBracket:
    # skip array
    inc parser.depth
    checkMaxDepth(parser)
    parser.advance() # consume the opening `[`
    while parser.curr.kind != jtkRBracket:
      skipValue(parser)           # skip the element
      if parser.curr.kind == jtkComma:
        parser.advance()
    parser.expectSkip(jtkRBracket)
    dec parser.depth
  else:
    parser.advance()

template ensureComma* {.inject.} =
  if parser.curr.kind == jtkComma:
    parser.advance()
  elif parser.curr.kind notin {jtkRBrace, jtkRBracket, jtkEOF}:
    parser.error(unexpectedTokenExpected % [$parser.curr.kind, "comma or closing brace/bracket"])



#
# Forward decl for JSON parsing
#
proc parseObject(parser: var JsonParser, obj: var JsonNode)
proc parseArray(parser: var JsonParser, arr: var JsonNode)

#
# JsonNode Objects
#
proc parseHook*(parser: var JsonParser, v: var JsonNode) =
  ## A hook to parse a JSON value into a JsonNode
  case parser.curr.kind
  of jtkLBrace:
    var obj = newJObject()
    parser.parseObject(obj)
    v = obj
  of jtkLBracket:
    var arr = newJArray()
    parser.parseArray(arr)
    v = arr
  of jtkString:
    v = newJString(parser.curr.value)
    parser.advance()
  of jtkNumber:
    try:
      v = newJInt(parseInt(parser.curr.value))
    except ValueError:
      v = newJFloat(parseFloat(parser.curr.value))
    parser.advance()
  of jtkTrue, jtkFalse:
    v = newJBool(parser.curr.kind == jtkTrue)
    parser.advance()
  of jtkNull:
    v = newJNull()
    parser.advance()
  else:
    parser.error(unexpectedToken % [$parser.curr.kind])

#
# Parse Hooks
#
proc parseHook*(parser: var JsonParser, v: var string) =
  ## A hook to parse string fields
  v = parser.curr.value
  parser.advance()

proc parseHook*[T: float|float32|float64](parser: var JsonParser, v: var T) =
  ## A hook to parse integer fields
  v = parser.curr.value.parseFloat()
  parser.advance()

proc parseHook*(parser: var JsonParser, v: var bool) =
  ## A hook to parse boolean fields
  v = parser.curr.kind == jtkTrue
  parser.advance()

proc parseHook*[K: string, V](parser: var JsonParser, v: var AnyTable[K, V]) =
  ## Parse JSON object into Table/OrderedTable and ref variants.
  when v is TableRef[K, V] or v is OrderedTableRef[K, V]:
    if parser.curr.kind == jtkNull:
      v = nil
      parser.advance()
      return

    when v is TableRef[K, V]:
      if v.isNil: v = newTable[K, V]() else: v[].clear()
    else:
      if v.isNil: v = newOrderedTable[K, V]() else: v[].clear()

  else:
    if parser.curr.kind == jtkNull:
      when v is Table[K, V]:
        v = initTable[K, V]()
      else:
        v = initOrderedTable[K, V]()
      parser.advance()
      return

    when v is Table[K, V]:
      v = initTable[K, V]()
    else:
      v = initOrderedTable[K, V]()

  parser.expectSkip(jtkLBrace) # consume '{' and move to first key/value or '}'
  while parser.curr.kind != jtkRBrace:
    if parser.curr.kind != jtkString:
      parser.error(unexpectedTokenExpected % [$parser.curr.kind, $jtkString])

    let key = parser.curr.value
    parser.advance()
    parser.expectSkip(jtkColon)

    var item: V
    parser.currentField = some(key)
    parser.parseHook(item)
    v[key] = item
    ensureComma()
  parser.expectSkip(jtkRBrace) # consume closing '}' and move on

proc parseHook*[T: enum](parser: var JsonParser, v: var T) =
  ## A hook to parse enum fields
  if parser.curr.kind == jtkString:
    let enumStr = parser.curr.value
    v = strutils.parseEnum[T](enumStr)
    parser.advance()
  elif parser.curr.kind == jtkNumber:
    let enumNum = parser.curr.value.parseInt() # it must be an integer
    v = T(enumNum)
    parser.advance()
  else:
    parser.error(unexpectedTokenExpected % [$parser.curr.kind, "string or number"])

proc parseHook*[T](parser: var JsonParser, v: var set[T]) = 
  ## A hook to parse set fields from JSON arrays
  parser.expectSkip(jtkLBracket) # start of array
  while parser.curr.kind != jtkRBracket:
    var item: T
    parser.parseHook(item)
    v.incl(item)
    if parser.curr.kind == jtkComma:
      parser.advance()
  parser.expectSkip(jtkRBracket) # end of array

proc parseHook*[T: distinct](parser: var JsonParser, v: var T) =
  ## A hook to parse distinct types by parsing their base type and then converting
  var tmp: T.distinctBase
  parser.parseHook(tmp)
  v = T(tmp)

proc parseHook*[T: Integers](parser: var JsonParser, v: var T) =
  ## A hook to parse integer fields
  v = cast[v.type](parser.curr.value.parseInt())
  parser.advance()

proc snakeCase(s: string): string =
  if s.len == 0: return ""
  result.add(s[0]) # preserve first char case
  for i in 1 ..< s.len:
    let c = s[i]
    if c != '_':
      result.add(c.toLowerAscii)

proc parseHook*[T: tuple](parser: var JsonParser, v: var T) =
  ## A hook to parse tuple fields (named tuples)
  parser.expectSkip(jtkLBrace) # start of object
  when T.isNamedTuple():
    while parser.curr.kind != jtkRBrace:
      if parser.curr.kind != jtkString:
        parser.error(unexpectedTokenExpected % [$parser.curr.kind, $jtkString])
      let key = parser.curr.value
      parser.advance()
      parser.expectSkip(jtkColon)
      var matched = false
      block all:
        for k, field in v.fieldPairs:
          if k == key or snakeCase(k) == snakeCase(key):
            var tmp: type(field)
            parser.parseHook(tmp)
            field = tmp
            matched = true
            break all
      if not matched:
        parser.skipValue()
      ensureComma()
    parser.expectSkip(jtkRBrace)
    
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

proc parseObjectHook[T, R](parser: var JsonParser, v: var T, renameVal: R) =
  ## Shared object parsing. `renameVal` is the value handed to `renameHook` so
  ## that ref objects can name their own type (e.g. a hook declared as
  ## `proc renameHook(v: MyRef, fieldName: var string)`), while plain objects
  ## pass themselves.
  inc parser.depth
  checkMaxDepth(parser)
  parser.expectSkip(jtkLBrace) # start of object
  while parser.curr.kind notin {jtkRBrace, jtkEof}:
    if parser.curr.kind != jtkString:
      parser.error(unexpectedTokenExpected % [$parser.curr.kind, $jtkString])

    let key = parser.curr.value
    var wireKey {.used.} = key
    when compiles(renameHook(renameVal, wireKey)):
      renameHook(renameVal, wireKey)

    # variant discriminator handling: initialize correct branch early
    when isObjectVariant(v):
      if wireKey == discriminatorFieldName(v):
        parser.advance()
        parser.expectSkip(jtkColon)

        var d: type(discriminatorField(v))
        parser.currentField = some(key)
        parser.parseHook(d)

        let prev = v
        new(v, d)
        copyFieldsBeforeRecCase(v, prev)
        ensureComma()
        continue

    var matched = false
    for objField, objVal in v.fieldPairs:
      # Get wire name for this field
      var fieldWireName = objField
      # TODO: Parse-time pragma support requires macro embedding in generic procs
      # For now, fields without renameHook use their field name
      if wireKey == fieldWireName:
        matched = true
        parser.advance()
        parser.expectSkip(jtkColon)

        when compiles(parser.parseHook(objVal)):
          parser.currentField = some(objField)
          parser.parseHook(objVal) # try to parse directly into the field (works for var fields)
        else:
          var tmp: type(objVal)
          parser.currentField = some(objField)
          parser.parseHook(tmp)
          when compiles(objVal = tmp):
            objVal = tmp
          else:
            parser.error("Field `" & objField & "` is immutable")
        ensureComma()
        break

    if not matched:
      # unknown key/value
      parser.advance()
      parser.expectSkip(jtkColon)
      parser.skipValue()
      ensureComma()

    if parser.curr.kind == jtkComma:
      parser.advance()

  parser.expectSkip(jtkRBrace)
  dec parser.depth

proc parseHook*[T: object](parser: var JsonParser, v: var T) =
  parser.parseObjectHook(v, v)

proc parseHook*[T: ref object](parser: var JsonParser, v: var T) =
  ## A hook to parse ref object fields
  if parser.curr.kind == jtkNull:
    v = nil
    parser.advance()
  else:
    if v.isNil:
      new(v)
    parser.parseObjectHook(v[], v)

proc parseHook*[T](parser: var JsonParser, v: var seq[T]) =
  ## A hook to parse sequence fields
  inc parser.depth
  checkMaxDepth(parser)
  parser.expectSkip(jtkLBracket) # start of array
  while parser.curr.kind != jtkRBracket:
    var item: T
    parser.parseHook(item)
    v.add(item)
    ensureComma()
  parser.expectSkip(jtkRBracket) # end of array
  dec parser.depth


proc parseHook*[T](parser: var JsonParser, v: var Option[T]) =
  ## A hook to parse a value wrapped in an Option type, treating null as
  ## None and any other value as Some(value).
  if parser.curr.kind == jtkNull:
    v = none(T)
    parser.advance()
  else:
    var tmp: T
    parser.parseHook(tmp)
    v = some(tmp)

#
# JSON Parsing Implementation
#
proc parseObject(parser: var JsonParser, obj: var JsonNode) =
  # Parse a JSON object
  inc parser.depth
  checkMaxDepth(parser)
  while parser.curr.kind != jtkRBrace:
    let token = parser.advance()
    case token.kind
    of jtkEOF:
      parser.error(errorEndOfFile % "object")
    of jtkString:
      let key = token.value
      let colonToken = parser.advance()
      if colonToken.kind != jtkColon:
        parser.error(unexpectedTokenExpected % [$colonToken.kind, $jtkColon])
      let valToken = parser.advance()
      case valToken.kind
      of jtkString:
        obj[key] = newJString(valToken.value)
      of jtkNumber:
        var numNode: JsonNode
        try:
          numNode = newJInt(parseInt(valToken.value))
        except ValueError:
          try:
            numNode = newJFloat(parseFloat(valToken.value))
          except ValueError:
            parser.error("Invalid number format: " & valToken.value)
        obj[key] = numNode
      of jtkTrue, jtkFalse:
        obj[key] = newJBool(valToken.kind == jtkTrue)
      of jtkNull:
        obj[key] = newJNull()
      of jtkLBrace:
        var nestedObj = newJObject()
        parser.parseObject(nestedObj)
        obj[key] = nestedObj
      of jtkLBracket:
        var nestArr = newJArray()
        parser.parseArray(nestArr)
        obj[key] = nestArr
      else:
        parser.error(unexpectedToken % [$valToken.kind])
    else:
      if parser.curr.kind notin {jtkComma, jtkRBrace, jtkEof}:
        parser.error(unexpectedToken % [$token.kind])
  parser.advance() # consume the closing '}'
  dec parser.depth

proc parseArray(parser: var JsonParser, arr: var JsonNode) =
  # Parse a JSON array to JsonNode
  inc parser.depth
  checkMaxDepth(parser)
  while parser.curr.kind != jtkRBracket:
    let token = parser.advance()
    case token.kind
    of jtkEOF:
      parser.error(errorEndOfFile % "array")
    of jtkLBracket:
      # nested array
      var nestedArr = newJArray()
      parser.parseArray(nestedArr)
      arr.add(nestedArr)
    of jtkString:
      arr.add(newJString(token.value))
    of jtkNumber:
      let num =
        try:
          newJInt(parseInt(token.value))
        except ValueError:
          newJFloat(parseFloat(token.value))
      arr.add(num)
    of jtkTrue, jtkFalse:
      arr.add(newJBool(token.kind == jtkTrue))
    of jtkNull:
      arr.add(newJNull())
    of jtkLBrace:
      var nestedObj = newJObject()
      parser.parseObject(nestedObj)
      arr.add(nestedObj)
    of jtkComma, jtkRBracket:
      continue
    else:
      parser.error(unexpectedToken % [$token.kind])
  parser.advance() # consume the closing ']'
  dec parser.depth

proc initParser(lexer: JsonLexer, opts: JsonOptions = nil): JsonParser =
  result = JsonParser(lexer: lexer, options: opts)
  result.curr = result.nextToken()
  result.next = result.nextToken()

proc parseAnyRoot(parser: var JsonParser): JsonNode =
  case parser.curr.kind
  of jtkLBrace:
    result = newJObject()
    parser.parseObject(result)
  of jtkLBracket:
    result = newJArray()
    parser.parseArray(result)
  of jtkNull:
    result = newJNull()
    parser.advance()
  of jtkString:
    result = newJString(parser.curr.value)
    parser.advance()
  of jtkNumber:
    try:
      result = newJInt(parseInt(parser.curr.value))
    except ValueError:
      result = newJFloat(parseFloat(parser.curr.value))
    parser.advance()
  of jtkTrue, jtkFalse:
    result = newJBool(parser.curr.kind == jtkTrue)
    parser.advance()
  else:
    parser.error(unexpectedToken % [$parser.curr.kind])

proc parseAnyRootL(parser: var JsonParser): JsonNode =
  result = newJArray()
  while parser.curr.kind != jtkEof:
    case parser.curr.kind
    of jtkLBrace:
      var obj = newJObject()
      parser.parseObject(obj)
      result.add(obj)
    of jtkLBracket:
      var arr = newJArray()
      parser.parseArray(arr)
      result.add(arr)
    else:
      parser.error(unexpectedToken % [$parser.curr.kind])

proc fromJson*(str: string): JsonNode =
  ## Parse a JSON from `str` and returns the standard `JsonNode`
  var parser = initParser(newJsonLexer(str))
  result = parseAnyRoot(parser)

proc fromJson*(str: string, opts: JsonOptions): JsonNode =
  ## Parse a JSON from `str` with options (e.g. maxDepth limit)
  var parser = initParser(newJsonLexer(str), opts)
  result = parseAnyRoot(parser)

proc fromJsonL*(str: string): JsonNode =
  ## Parse line-delimited JSON from `str` and returns a `JsonNode` array
  var parser = initParser(newJsonLexer(str))
  result = parseAnyRootL(parser)

when not defined(openparserNoMmap):
  proc fromJson*(mapped: MemFile): JsonNode =
    ## Parse JSON directly from mapped memory.
    var parser = initParser(newJsonLexer(mapped.mem, mapped.size))
    result = parseAnyRoot(parser)

  proc fromJson*(mapped: MemFile, opts: JsonOptions): JsonNode =
    ## Parse JSON directly from mapped memory with options.
    var parser = initParser(newJsonLexer(mapped.mem, mapped.size), opts)
    result = parseAnyRoot(parser)

  proc fromJsonL*(mapped: MemFile): JsonNode =
    ## Parse line-delimited JSON directly from mapped memory.
    var parser = initParser(newJsonLexer(mapped.mem, mapped.size))
    result = parseAnyRootL(parser)

  proc fromJsonFile*(filename: string): JsonNode =
    ## Parse JSON from a memory-mapped file.
    var mf = memfiles.open(filename, fmRead)
    defer: mf.close()
    result = fromJson(mf)

  proc fromJsonFile*(filename: string, opts: JsonOptions): JsonNode =
    ## Parse JSON from a memory-mapped file with options.
    var mf = memfiles.open(filename, fmRead)
    defer: mf.close()
    result = fromJson(mf, opts)

  proc fromJsonLFile*(filename: string): JsonNode =
    ## Parse JSON-L from a memory-mapped file.
    var mf = memfiles.open(filename, fmRead)
    defer: mf.close()
    result = fromJsonL(mf)

#
# Nim Objects
#
proc parseJson[T: object|ref object](parser: var JsonParser, v: var T) =
  # Parse a JSON object into a Nim object of type T, using the appropriate parse hooks for each field.
  case parser.curr.kind
  of jtkLBrace:
    parser.parseHook(v)
  else:
    parser.error(unexpectedToken % [$parser.curr.kind])

proc parseJson[T](parser: var JsonParser, v: var seq[T]) =
  ## Parse a JSON array into a Nim seq.
  parser.parseHook(v)

proc parseJson(parser: var JsonParser, v: var bool) =
  ## Parse a JSON boolean.
  parser.parseHook(v)

proc parseJson(parser: var JsonParser, v: var string) =
  ## Parse a JSON string.
  parser.parseHook(v)

proc parseJson[T: SomeInteger](parser: var JsonParser, v: var T) =
  ## Parse a JSON integer.
  parser.parseHook(v)

proc parseJson[T: SomeFloat](parser: var JsonParser, v: var T) =
  ## Parse a JSON float.
  parser.parseHook(v)

proc parseJson(parser: var JsonParser, v: var JsonNode) =
  # Parse a JSON value into a JsonNode, handling objects and arrays recursively.
  case parser.curr.kind
  of jtkLBrace:
    parser.parseObject(v)
  of jtkLBracket:
    parser.parseArray(v)
  else:
    parser.error(unexpectedToken % [$parser.curr.kind])

macro fromJsonMacro(x: typed, str: typed): untyped =
  ## Compile-time optimized JSON parsing. Generates hash-based field dispatch
  ## instead of linear fieldPairs scan, giving O(1) field lookup.
  let tInst = x.getTypeInst()
  let t = (if tInst.kind == nnkBracketExpr: tInst[1] else: tInst)
  if t.kind != nnkSym:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`))
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))
  let typeSym = t
  var valImpl = typeSym.getImpl()
  if valImpl.kind != nnkTypeDef:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`))
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))

  # Unwrap type definition
  var isRef = false
  var tObj: NimNode
  case valImpl.kind
  of nnkTypeDef:
    let objBody = valImpl[2]
    if objBody.kind == nnkRefTy:
      isRef = true
      tObj = objBody[0]
      if tObj.kind == nnkSym:
        tObj = tObj.getTypeImpl()
    elif objBody.kind == nnkObjectTy:
      tObj = objBody
    else:
      tObj = nil
  of nnkObjectTy:
    tObj = valImpl
  else:
    tObj = nil

  # Fall back to generic parseJson for non-object types
  if tObj == nil or tObj.kind != nnkObjectTy:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`))
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))

  # Inherited objects only list their own fields in recList; fall back to
  # generic parseJson so parent fields are preserved.
  for child in tObj:
    if child.kind == nnkOfInherit:
      var inheritStmtList = newStmtList()
      inheritStmtList.add quote do:
        var tmp: `t`
        var parser = JsonParser(lexer: newJsonLexer(`str`))
        parser.curr = parser.nextToken()
        parser.next = parser.nextToken()
        parser.parseJson(tmp)
        ensureMove(tmp)
      return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), inheritStmtList))

  # Extract fields from the object type
  let recList = tObj[2]
  var fields: seq[(string, string, int)] # (fieldName, wireName, hash)
  var hasRecCase = false

  for field in recList:
    if field.kind == nnkRecCase:
      hasRecCase = true
      break

  # Variant objects need special handling - fall back to generic parseObjectHook
  if hasRecCase:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`))
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))

  for field in recList:
    case field.kind
    of nnkSym:
      let fieldName = field.strVal
      fields.add((fieldName, fieldName, cast[int](fnv1a(fieldName))))
    of nnkIdentDefs:
      for idx in 0 ..< field.len - 2:
        let nameNode = field[idx]
        var actualNameNode: NimNode
        var pragmaNode: NimNode = nil
        case nameNode.kind
        of nnkPostfix:
          actualNameNode = nameNode[1]
        of nnkPragmaExpr:
          let inner = nameNode[0]
          case inner.kind
          of nnkPostfix: actualNameNode = inner[1]
          else: actualNameNode = inner
          pragmaNode = nameNode[1]
        of nnkIdent, nnkSym:
          actualNameNode = nameNode
        else:
          continue
        if actualNameNode.kind notin {nnkIdent, nnkSym}:
          continue
        let fieldName = actualNameNode.strVal
        if fieldName.len == 0:
          continue
        var wireName = fieldName
        if pragmaNode != nil and pragmaNode.kind == nnkPragma:
          for pragmaChild in pragmaNode:
            if pragmaChild.kind in {nnkCall, nnkExprColonExpr}:
              let pragmaName = pragmaChild[0]
              let pName = if pragmaName.kind == nnkSym: pragmaName.strVal else: $pragmaName
              if pName == "json":
                # pragma value may be StrLit
                wireName = pragmaChild[1].strVal
        fields.add((fieldName, wireName, cast[int](fnv1a(wireName))))
    else:
      discard

  # Group fields by hash to handle collisions
  var hashGroups: Table[int, seq[(string, string)]]
  for (fieldName, wireName, hashVal) in fields:
    if hashVal notin hashGroups:
      hashGroups[hashVal] = @[]
    hashGroups[hashVal].add((fieldName, wireName))

  # Build identifiers for the generated code
  let vIdent = ident("v")
  let parserIdent = ident("parser")
  let wireKeyIdent = ident("wireKey")
  let wireKeyHashIdent = ident("wireKeyHash")

  # Build the case statement for field dispatch
  var caseStmt = nnkCaseStmt.newTree(wireKeyHashIdent)
  for hashVal, group in hashGroups:
    if group.len == 1:
      let (fieldName, wireName) = group[0]
      let fieldNameIdent = ident(fieldName)
      let body = newStmtList(
        quote do:
          `parserIdent`.currentField = some(`wireName`)
          `parserIdent`.parseHook(`vIdent`.`fieldNameIdent`)
      )
      caseStmt.add(nnkOfBranch.newTree(newIntLitNode(hashVal), body))
    else:
      var ifStmt = newNimNode(nnkIfStmt)
      for i, (fieldName, wireName) in group:
        let fieldNameIdent = ident(fieldName)
        let cond = infix(wireKeyIdent, "==", newStrLitNode(wireName))
        let body = quote do:
          `parserIdent`.currentField = some(`wireName`)
          `parserIdent`.parseHook(`vIdent`.`fieldNameIdent`)
        ifStmt.add(nnkElifBranch.newTree(cond, body))
      caseStmt.add(nnkOfBranch.newTree(newIntLitNode(hashVal), newStmtList(ifStmt)))
  caseStmt.add(nnkElse.newTree(newStmtList(
    newCall(newDotExpr(parserIdent, ident"skipValue"))
  )))

  # Build the while-loop body
  var whileBody = newStmtList()
  whileBody.add quote do:
    if `parserIdent`.curr.kind != jtkString:
      `parserIdent`.error(unexpectedTokenExpected % [$`parserIdent`.curr.kind, $jtkString])
    let key = `parserIdent`.curr.value
    var `wireKeyIdent` = key
    when compiles(renameHook(`vIdent`, `wireKeyIdent`)):
      renameHook(`vIdent`, `wireKeyIdent`)
    when isObjectVariant(`vIdent`):
      if `wireKeyIdent` == discriminatorFieldName(`vIdent`):
        `parserIdent`.advance()
        `parserIdent`.expectSkip(jtkColon)
        var d: type(discriminatorField(`vIdent`))
        `parserIdent`.currentField = some(key)
        `parserIdent`.parseHook(d)
        let prev = `vIdent`
        new(`vIdent`, d)
        copyFieldsBeforeRecCase(`vIdent`, prev)
        if `parserIdent`.curr.kind == jtkComma:
          `parserIdent`.advance()
        continue
    let `wireKeyHashIdent` = cast[int](fnv1a(`wireKeyIdent`))
    `parserIdent`.advance()
    `parserIdent`.expectSkip(jtkColon)
  whileBody.add(caseStmt)
  whileBody.add quote do:
    if `parserIdent`.curr.kind == jtkComma:
      `parserIdent`.advance()

  # Build the entire generated code as a single AST
  var blockBody = newStmtList()
  blockBody.add quote do:
    var `vIdent`: `t`
    var `parserIdent` = JsonParser(lexer: newJsonLexer(`str`))
    `parserIdent`.curr = `parserIdent`.nextToken()
    `parserIdent`.next = `parserIdent`.nextToken()

  if isRef:
    blockBody.add quote do:
      if `parserIdent`.curr.kind == jtkNull:
        `vIdent` = nil
        `parserIdent`.advance()
      else:
        if `vIdent`.isNil:
          new(`vIdent`)
        inc `parserIdent`.depth
        checkMaxDepth(`parserIdent`)
        `parserIdent`.expectSkip(jtkLBrace)
        while `parserIdent`.curr.kind notin {jtkRBrace, jtkEof}:
          `whileBody`
        `parserIdent`.expectSkip(jtkRBrace)
        dec `parserIdent`.depth
  else:
    blockBody.add quote do:
      inc `parserIdent`.depth
      checkMaxDepth(`parserIdent`)
      `parserIdent`.expectSkip(jtkLBrace)
      while `parserIdent`.curr.kind notin {jtkRBrace, jtkEof}:
        `whileBody`
      `parserIdent`.expectSkip(jtkRBrace)
      dec `parserIdent`.depth

  blockBody.add quote do:
    ensureMove(`vIdent`)
  result = newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockBody))

macro fromJsonMacroOpts(x: typed, str: typed, opts: JsonOptions): untyped =
  ## Same as fromJsonMacro but accepts JsonOptions (e.g. maxDepth).
  let tInst = x.getTypeInst()
  let t = (if tInst.kind == nnkBracketExpr: tInst[1] else: tInst)
  if t.kind != nnkSym:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`), options: `opts`)
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))
  let typeSym = t
  var valImpl = typeSym.getImpl()
  if valImpl.kind != nnkTypeDef:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`), options: `opts`)
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))

  # Unwrap type definition
  var isRef = false
  var tObj: NimNode
  case valImpl.kind
  of nnkTypeDef:
    let objBody = valImpl[2]
    if objBody.kind == nnkRefTy:
      isRef = true
      tObj = objBody[0]
      if tObj.kind == nnkSym:
        tObj = tObj.getTypeImpl()
    elif objBody.kind == nnkObjectTy:
      tObj = objBody
    else:
      tObj = nil
  of nnkObjectTy:
    tObj = valImpl
  else:
    tObj = nil

  if tObj == nil or tObj.kind != nnkObjectTy:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`), options: `opts`)
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))

  # Inherited objects only list their own fields in recList; fall back to
  # generic parseJson so parent fields are preserved.
  for child in tObj:
    if child.kind == nnkOfInherit:
      var inheritStmtList = newStmtList()
      inheritStmtList.add quote do:
        var tmp: `t`
        var parser = JsonParser(lexer: newJsonLexer(`str`), options: `opts`)
        parser.curr = parser.nextToken()
        parser.next = parser.nextToken()
        parser.parseJson(tmp)
        ensureMove(tmp)
      return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), inheritStmtList))

  let recList = tObj[2]
  var fields: seq[(string, string, int)]
  var hasRecCase = false

  for field in recList:
    if field.kind == nnkRecCase:
      hasRecCase = true
      break

  # Variant objects need special handling - fall back to generic parseObjectHook
  if hasRecCase:
    var blockStmtList = newStmtList()
    blockStmtList.add quote do:
      var tmp: `t`
      var parser = JsonParser(lexer: newJsonLexer(`str`), options: `opts`)
      parser.curr = parser.nextToken()
      parser.next = parser.nextToken()
      parser.parseJson(tmp)
      ensureMove(tmp)
    return newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockStmtList))

  for field in recList:
    case field.kind
    of nnkSym:
      let fieldName = field.strVal
      fields.add((fieldName, fieldName, cast[int](fnv1a(fieldName))))
    of nnkIdentDefs:
      for idx in 0 ..< field.len - 2:
        let nameNode = field[idx]
        var actualNameNode: NimNode
        var pragmaNode: NimNode = nil
        case nameNode.kind
        of nnkPostfix:
          actualNameNode = nameNode[1]
        of nnkPragmaExpr:
          let inner = nameNode[0]
          case inner.kind
          of nnkPostfix: actualNameNode = inner[1]
          else: actualNameNode = inner
          pragmaNode = nameNode[1]
        of nnkIdent, nnkSym:
          actualNameNode = nameNode
        else:
          continue
        if actualNameNode.kind notin {nnkIdent, nnkSym}:
          continue
        let fieldName = actualNameNode.strVal
        if fieldName.len == 0:
          continue
        var wireName = fieldName
        if pragmaNode != nil and pragmaNode.kind == nnkPragma:
          for pragmaChild in pragmaNode:
            if pragmaChild.kind in {nnkCall, nnkExprColonExpr}:
              let pragmaName = pragmaChild[0]
              let pName = if pragmaName.kind == nnkSym: pragmaName.strVal else: $pragmaName
              if pName == "json":
                wireName = pragmaChild[1].strVal
        fields.add((fieldName, wireName, cast[int](fnv1a(wireName))))
    else:
      discard

  var hashGroups: Table[int, seq[(string, string)]]
  for (fieldName, wireName, hashVal) in fields:
    if hashVal notin hashGroups:
      hashGroups[hashVal] = @[]
    hashGroups[hashVal].add((fieldName, wireName))

  let vIdent = ident("v")
  let parserIdent = ident("parser")
  let wireKeyIdent = ident("wireKey")
  let wireKeyHashIdent = ident("wireKeyHash")

  var caseStmt = nnkCaseStmt.newTree(wireKeyHashIdent)
  for hashVal, group in hashGroups:
    if group.len == 1:
      let (fieldName, wireName) = group[0]
      let fieldNameIdent = ident(fieldName)
      let body = newStmtList(
        quote do:
          `parserIdent`.currentField = some(`wireName`)
          `parserIdent`.parseHook(`vIdent`.`fieldNameIdent`)
      )
      caseStmt.add(nnkOfBranch.newTree(newIntLitNode(hashVal), body))
    else:
      var ifStmt = newNimNode(nnkIfStmt)
      for i, (fieldName, wireName) in group:
        let fieldNameIdent = ident(fieldName)
        let cond = infix(wireKeyIdent, "==", newStrLitNode(wireName))
        let body = quote do:
          `parserIdent`.currentField = some(`wireName`)
          `parserIdent`.parseHook(`vIdent`.`fieldNameIdent`)
        ifStmt.add(nnkElifBranch.newTree(cond, body))
      caseStmt.add(nnkOfBranch.newTree(newIntLitNode(hashVal), newStmtList(ifStmt)))
  caseStmt.add(nnkElse.newTree(newStmtList(
    newCall(newDotExpr(parserIdent, ident"skipValue"))
  )))

  var whileBody = newStmtList()
  whileBody.add quote do:
    if `parserIdent`.curr.kind != jtkString:
      `parserIdent`.error(unexpectedTokenExpected % [$`parserIdent`.curr.kind, $jtkString])
    let key = `parserIdent`.curr.value
    var `wireKeyIdent` = key
    when compiles(renameHook(`vIdent`, `wireKeyIdent`)):
      renameHook(`vIdent`, `wireKeyIdent`)
    when isObjectVariant(`vIdent`):
      if `wireKeyIdent` == discriminatorFieldName(`vIdent`):
        `parserIdent`.advance()
        `parserIdent`.expectSkip(jtkColon)
        var d: type(discriminatorField(`vIdent`))
        `parserIdent`.currentField = some(key)
        `parserIdent`.parseHook(d)
        let prev = `vIdent`
        new(`vIdent`, d)
        copyFieldsBeforeRecCase(`vIdent`, prev)
        if `parserIdent`.curr.kind == jtkComma:
          `parserIdent`.advance()
        continue
    let `wireKeyHashIdent` = cast[int](fnv1a(`wireKeyIdent`))
    `parserIdent`.advance()
    `parserIdent`.expectSkip(jtkColon)
  whileBody.add(caseStmt)
  whileBody.add quote do:
    if `parserIdent`.curr.kind == jtkComma:
      `parserIdent`.advance()

  var blockBody = newStmtList()
  blockBody.add quote do:
    var `vIdent`: `t`
    var `parserIdent` = JsonParser(lexer: newJsonLexer(`str`), options: `opts`)
    `parserIdent`.curr = `parserIdent`.nextToken()
    `parserIdent`.next = `parserIdent`.nextToken()

  if isRef:
    blockBody.add quote do:
      if `parserIdent`.curr.kind == jtkNull:
        `vIdent` = nil
        `parserIdent`.advance()
      else:
        if `vIdent`.isNil:
          new(`vIdent`)
        inc `parserIdent`.depth
        checkMaxDepth(`parserIdent`)
        `parserIdent`.expectSkip(jtkLBrace)
        while `parserIdent`.curr.kind notin {jtkRBrace, jtkEof}:
          `whileBody`
        `parserIdent`.expectSkip(jtkRBrace)
        dec `parserIdent`.depth
  else:
    blockBody.add quote do:
      inc `parserIdent`.depth
      checkMaxDepth(`parserIdent`)
      `parserIdent`.expectSkip(jtkLBrace)
      while `parserIdent`.curr.kind notin {jtkRBrace, jtkEof}:
        `whileBody`
      `parserIdent`.expectSkip(jtkRBrace)
      dec `parserIdent`.depth

  blockBody.add quote do:
    ensureMove(`vIdent`)
  result = newStmtList().add(newBlockStmt(genSym(nskLabel, "voodoo"), blockBody))

proc fromJson*[T](s: string, x: typedesc[T]): T =
  ## Provide a direct to object conversion from JSON string to Nim objects
  when x is JsonNode:
    return fromJson(s)
  else:
    return fromJsonMacro(x, s)

proc fromJson*[T](s: string, x: typedesc[T], opts: JsonOptions): T =
  ## Provide a direct to object conversion from JSON string to Nim objects with options
  when x is JsonNode:
    return fromJson(s, opts)
  else:
    return fromJsonMacroOpts(x, s, opts)

# JsonNode to Nim Object conversion
macro toJsonNodeMacro(v: typed): JsonNode =
  ## Compile-time optimized T -> JsonNode conversion. Generates direct
  ## JObject/JArray construction instead of the toJson-then-fromJson round-trip.
  let tInst = v.getTypeInst()
  var typeSym: NimNode
  case tInst.kind
  of nnkSym:
    typeSym = tInst
  of nnkBracketExpr:
    # Generic instance like seq[Foo] or Option[Foo] – not a plain object
    if tInst.len > 1 and tInst[1].kind == nnkSym:
      typeSym = tInst[1]
    else:
      return quote do:
        fromJson(toJson(`v`))
  else:
    return quote do:
      fromJson(toJson(`v`))
  # typeSym must be a symbol to call getImpl
  if typeSym.kind != nnkSym:
    return quote do:
      fromJson(toJson(`v`))
  var valImpl: NimNode
  try:
    valImpl = typeSym.getImpl()
  except:
    return quote do:
      fromJson(toJson(`v`))

  # Unwrap type definition to get object body
  var tObj: NimNode
  case valImpl.kind
  of nnkTypeDef:
    let objBody = valImpl[2]
    if objBody.kind == nnkRefTy:
      tObj = objBody[0]
      if tObj.kind == nnkSym:
        tObj = tObj.getTypeImpl()
    elif objBody.kind == nnkObjectTy:
      tObj = objBody
    else:
      tObj = nil
  of nnkObjectTy:
    tObj = valImpl
  else:
    tObj = nil

  # Fall back for non-object types
  if tObj == nil or tObj.kind != nnkObjectTy:
    return quote do:
      fromJson(toJson(`v`))

  # Inherited objects only list their own fields in recList; fall back to
  # the string round-trip so parent fields are preserved (x86 `-mavx2`
  # builds hit this via ActivityPub `object of ...` types returning `{}`).
  for child in tObj:
    if child.kind == nnkOfInherit:
      return quote do:
        fromJson(toJson(`v`))

  let recList = tObj[2]
  # Check for variant objects - fall back for now
  for field in recList:
    if field.kind == nnkRecCase:
      return quote do:
        fromJson(toJson(`v`))

  # Build JObject field assignments
  var fieldAssignments = newStmtList()
  let objSym = genSym(nskVar, "obj")
  for field in recList:
    case field.kind
    of nnkSym:
      let fieldName = field.strVal
      let fieldDot = newDotExpr(v, ident(fieldName))
      let parseCall = newCall(ident"toJsonNode", fieldDot)
      let keyVal = newStrLitNode(fieldName)
      let bracket = nnkBracketExpr.newTree(objSym, keyVal)
      let assign = newAssignment(bracket, parseCall)
      fieldAssignments.add assign
    of nnkIdentDefs:
      for idx in 0 ..< field.len - 2:
        let nameNode = field[idx]
        var actualNameNode: NimNode
        var pragmaNode: NimNode = nil
        case nameNode.kind
        of nnkPostfix:
          actualNameNode = nameNode[1]
        of nnkPragmaExpr:
          let inner = nameNode[0]
          case inner.kind
          of nnkPostfix: actualNameNode = inner[1]
          else: actualNameNode = inner
          pragmaNode = nameNode[1]
        of nnkIdent, nnkSym:
          actualNameNode = nameNode
        else:
          continue
        if actualNameNode.kind notin {nnkIdent, nnkSym}:
          continue
        let fieldName = actualNameNode.strVal
        if fieldName.len == 0:
          continue
        var wireName = fieldName
        if pragmaNode != nil and pragmaNode.kind == nnkPragma:
          for pragmaChild in pragmaNode:
            if pragmaChild.kind in {nnkCall, nnkExprColonExpr}:
              let pragmaName = pragmaChild[0]
              let pName = if pragmaName.kind == nnkSym: pragmaName.strVal else: $pragmaName
              if pName == "json":
                wireName = pragmaChild[1].strVal
        let fieldDot = newDotExpr(v, ident(fieldName))
        let parseCall = newCall(ident"toJsonNode", fieldDot)
        let keyVal = newStrLitNode(wireName)
        let bracket = nnkBracketExpr.newTree(objSym, keyVal)
        let assign = newAssignment(bracket, parseCall)
        fieldAssignments.add assign
    else:
      discard

  result = quote do:
    var `objSym` = newJObject()
    `fieldAssignments`
    `objSym`

proc toJsonNode*[T](v: T): JsonNode =
  ## Convert any Nim value to a JsonNode. For objects, this generates direct
  ## JObject construction at compile time, avoiding the toJson-then-fromJson
  ## string round-trip.
  when T is JsonNode:
    result = v
  elif T is ref object:
    if v.isNil:
      result = newJNull()
    else:
      result = toJsonNodeMacro(v[])
  elif T is object:
    result = toJsonNodeMacro(v)
  else:
    result = fromJson(toJson(v))
