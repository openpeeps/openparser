import std/[unittest, sequtils, strutils]
import ../src/openparser/regex/[lexer, parser, compiler, prefilter, vm]

#
# Helpers
#

proc substr(input: string, m: MatchResult): string =
  if m.matched: input[m.start ..< m.stop] else: ""

#
# Lexer – edge cases
#

suite "Lexer – edge cases":
  test "empty input yields EOF immediately":
    var lex = initRegexLexer("")
    check lex.getToken().kind == tkEof

  test "comma token":
    var lex = initRegexLexer(",")
    check lex.getToken().kind == tkComma

  test "caret token":
    var lex = initRegexLexer("^")
    check lex.getToken().kind == tkCaret

  test "dollar token":
    var lex = initRegexLexer("$")
    check lex.getToken().kind == tkDollar

  test "pipe token":
    var lex = initRegexLexer("|")
    check lex.getToken().kind == tkPipe

  test "hyphen token standalone":
    var lex = initRegexLexer("-")
    check lex.getToken().kind == tkHyphen

  test "lbrace rbrace tokens":
    var lex = initRegexLexer("{}")
    check lex.getToken().kind == tkLBrace
    check lex.getToken().kind == tkRBrace

  test "escape backslash-b":
    var lex = initRegexLexer(r"\b")
    let tok = lex.getToken()
    check tok.kind == tkEscaped
    check tok.lexeme[0] == 'b'

  test "escape backslash-S":
    var lex = initRegexLexer(r"\S")
    let tok = lex.getToken()
    check tok.kind == tkEscaped
    check tok.lexeme[0] == 'S'

  test "sequence of meta tokens":
    var lex = initRegexLexer("()|")
    check lex.getToken().kind == tkLParen
    check lex.getToken().kind == tkRParen
    check lex.getToken().kind == tkPipe
    check lex.getToken().kind == tkEof

  test "multi-digit number token":
    var lex = initRegexLexer("42")
    let tok = lex.getToken()
    check tok.kind == tkNumber
    check tok.lexeme == "42"

  test "lexeme stored on dot":
    var lex = initRegexLexer(".")
    let tok = lex.getToken()
    check tok.lexeme == "."

  test "pos advances correctly":
    var lex = initRegexLexer("abc")
    let t0 = lex.getToken(); check t0.pos == 0
    let t1 = lex.getToken(); check t1.pos == 1
    let t2 = lex.getToken(); check t2.pos == 2

#
# Parser – edge cases
#

suite "Parser – edge cases":
  test "alternation with empty right branch still parses":
    # a| — the empty right branch matches the empty string
    var vm = initRegexVM(compile("a|"))
    check vm.match("a").matched
    check vm.match("").matched
    check not vm.match("b").matched
    vm.closeRegexVM()
    var vm2 = initRegexVM(compile("|a"))
    check vm2.match("a").matched
    check vm2.match("").matched
    vm2.closeRegexVM()

  test "quantifier on char class":
    var p = initRegexParser("[0-9]+")
    let ast = p.parse()
    check ast.kind == rnQuantifier
    check ast.operand.kind == rnCharClass

  test "quantifier on group":
    var p = initRegexParser("(ab)+")
    let ast = p.parse()
    check ast.kind == rnQuantifier
    check ast.operand.kind == rnGroup

  test "nested quantifiers via groups":
    var p = initRegexParser("(a+)+")
    let ast = p.parse()
    check ast.kind == rnQuantifier
    check ast.operand.kind == rnGroup

  test "dot quantified":
    var p = initRegexParser(".+")
    let ast = p.parse()
    check ast.kind == rnQuantifier
    check ast.operand.kind == rnDot

  test "char class with multiple ranges":
    var p = initRegexParser("[a-zA-Z0-9]")
    let ast = p.parse()
    check ast.kind == rnCharClass
    check ast.items.len == 3

  test "char class with single char items":
    var p = initRegexParser("[abc]")
    let ast = p.parse()
    check ast.kind == rnCharClass
    check ast.items.len == 3
    check not ast.items[0].isRange

  test "lazy plus":
    var p = initRegexParser("a+?")
    let ast = p.parse()
    check ast.kind == rnQuantifier
    check ast.lazy
    check ast.min == 1

  test "lazy question":
    var p = initRegexParser("a??")
    let ast = p.parse()
    check ast.kind == rnQuantifier
    check ast.lazy
    check ast.min == 0
    check ast.max == 1

  test "anchor-only pattern start":
    var p = initRegexParser("^")
    let ast = p.parse()
    check ast.kind == rnAnchorStart

  test "anchor-only pattern end":
    var p = initRegexParser("$")
    let ast = p.parse()
    check ast.kind == rnAnchorEnd

  test "capture count three groups":
    var p = initRegexParser("(a)(b)(c)")
    discard p.parse()
    check p.captureCount == 3

  test "capture count nested counts both":
    var p = initRegexParser("((a))")
    discard p.parse()
    check p.captureCount == 2

#
# Compiler – structural checks
#

suite "Compiler – structural checks":
  test "question quantifier produces split":
    let prog = compile("a?")
    check prog.instrs.anyIt(it.op in {opSplit, opSplitLazy})

  test "char class negated stored correctly":
    let prog = compile("[^0-9]")
    check prog.classes.len == 1
    check prog.classes[0].negated

  test "char class not negated stored correctly":
    let prog = compile("[0-9]")
    check prog.classes.len == 1
    check not prog.classes[0].negated

  test "escape w compiles to opEscapeClass":
    let prog = compile(r"\w")
    check prog.instrs[0].op == opEscapeClass

  test "escape s compiles to opEscapeClass":
    let prog = compile(r"\s")
    check prog.instrs[0].op == opEscapeClass

  test "anchor end compiles to opAnchorEnd":
    let prog = compile("$")
    check prog.instrs[0].op == opAnchorEnd

  test "two char classes produce two entries":
    let prog = compile("[a-z][0-9]")
    check prog.classes.len == 2

  test "range {2,4} does not inline more than 4 copies":
    let prog = compile("a{2,4}")
    let charCount = prog.instrs.countIt(it.op == opChar and it.arg1 == ord('a'))
    check charCount <= 4
    check charCount >= 2

  test "always ends with opMatch":
    for pat in ["a", "a+", "a|b", "[0-9]", r"\d+"]:
      let prog = compile(pat)
      check prog.instrs[^1].op == opMatch

  test "numCaptures zero for no groups":
    let prog = compile("abc")
    check prog.numCaptures == 0

#
# VM – match correctness
#

suite "VM – match correctness":
  test "word boundary pattern \\w+":
    var vm = initRegexVM(compile(r"^\w+$"))
    check vm.match("hello123").matched
    check not vm.match("hello 123").matched

  test "escape \\W rejects word chars":
    var vm = initRegexVM(compile(r"^\W+$"))
    check vm.match("!@#").matched
    check not vm.match("abc").matched

  test "escape \\S matches non-space":
    var vm = initRegexVM(compile(r"^\S+$"))
    check vm.match("hello").matched
    check not vm.match("hel lo").matched

  test "digit class range {3,5}":
    var vm = initRegexVM(compile(r"^\d{3,5}$"))
    check not vm.match("12").matched
    check vm.match("123").matched
    check vm.match("12345").matched
    check not vm.match("123456").matched

  test "alternation three branches":
    var vm = initRegexVM(compile("^(red|green|blue)$"))
    check vm.match("red").matched
    check vm.match("green").matched
    check vm.match("blue").matched
    check not vm.match("yellow").matched

  test "dot does not match newline":
    var vm = initRegexVM(compile("^.$"))
    check vm.match("a").matched
    check not vm.match("\n").matched

  test "hex literal pattern":
    var vm = initRegexVM(compile(r"^0[xX][0-9a-fA-F]+$"))
    check vm.match("0xff").matched
    check vm.match("0X1A2B").matched
    check not vm.match("0b101").matched

  test "optional suffix":
    var vm = initRegexVM(compile(r"^\d+[uUlL]?$"))
    check vm.match("42").matched
    check vm.match("42u").matched
    check vm.match("42L").matched
    check not vm.match("42x").matched

  test "star allows empty":
    var vm = initRegexVM(compile(r"^[a-z]*$"))
    check vm.match("").matched
    check vm.match("abc").matched

  test "plus requires at least one":
    var vm = initRegexVM(compile(r"^[a-z]+$"))
    check not vm.match("").matched
    check vm.match("a").matched

#
# VM – vm.find correctness using start/stop
#

suite "VM – vm.find via start/stop":
  test "find returns correct start position":
    var vm = initRegexVM(compile(r"\d+"))
    let m = vm.find("abc 99 def")
    check m.matched
    check m.start == 4
    check m.stop == 6

  test "find hex literal in source":
    var vm = initRegexVM(compile(r"0[xX][0-9a-fA-F]+"))
    let src = "value = 0xDEAD + 1"
    let m = vm.find(src)
    check m.matched
    check substr(src, m) == "0xDEAD"

  test "find word at start":
    var vm = initRegexVM(compile(r"\w+"))
    let src = "hello world"
    let m = vm.find(src)
    check m.matched
    check m.start == 0
    check substr(src, m) == "hello"

  test "find with ^ only matches position 0":
    var vm = initRegexVM(compile(r"^\w+"))
    check vm.find("hello world").matched
    check not vm.find("  hello").matched

  test "find last word not returned by vm.find (returns first)":
    var vm = initRegexVM(compile(r"\w+"))
    let m = vm.find("one two three")
    check m.matched
    check substr("one two three", m) == "one"

  test "find returns no match on empty input":
    var vm = initRegexVM(compile(r"\d+"))
    check not vm.find("").matched

  test "find match at end of string":
    var vm = initRegexVM(compile(r"\d+"))
    let src = "value=42"
    let m = vm.find(src)
    check m.matched
    check m.stop == src.len

#
# VM – vm.findAll correctness
#

suite "VM – vm.findAll correctness":
  test "findAll returns all non-overlapping words":
    var vm = initRegexVM(compile(r"\w+"))
    let ms = vm.findAll("one two three")
    check ms.len == 3
    check "one two three"[ms[0].start..<ms[0].stop] == "one"
    check "one two three"[ms[1].start..<ms[1].stop] == "two"
    check "one two three"[ms[2].start..<ms[2].stop] == "three"

  test "findAll hex numbers":
    var vm = initRegexVM(compile(r"0[xX][0-9a-fA-F]+"))
    let src = "0xff, 0x1A, 0xBEEF"
    let ms = vm.findAll(src)
    check ms.len == 3

  test "findAll results are ordered by start":
    var vm = initRegexVM(compile(r"\d+"))
    let src = "1 22 333 4444"
    let ms = vm.findAll(src)
    check ms.len == 4
    for i in 1 ..< ms.len:
      check ms[i].start > ms[i-1].start

  test "findAll no overlap: stop of prev <= start of next":
    var vm = initRegexVM(compile(r"\w+"))
    let ms = vm.findAll("aa bb cc")
    check ms.len == 3
    check ms[1].start >= ms[0].stop
    check ms[2].start >= ms[1].stop

  test "findAll on pattern with no matches returns empty":
    var vm = initRegexVM(compile(r"\d+"))
    check vm.findAll("no numbers here").len == 0

  test "findAll single-char matches":
    var vm = initRegexVM(compile("a"))
    let ms = vm.findAll("banana")
    check ms.len == 3

#
# VM – greedy vs lazy length check (avoiding groupStr)
#

suite "VM – greedy vs lazy match length":
  test "greedy .+ matches longer span than lazy .+?":
    let src = "<b>bold</b>"
    var vmLazy   = initRegexVM(compile(r"<.+?>"))
    var vmGreedy = initRegexVM(compile(r"<.+>"))
    let mLazy   = vmLazy.find(src)
    let mGreedy = vmGreedy.find(src)
    check mLazy.matched
    check mGreedy.matched
    # greedy must consume at least as many chars as lazy
    check (mGreedy.stop - mGreedy.start) >= (mLazy.stop - mLazy.start)

  test "lazy .+? vm.finds shortest possible match":
    let src = "<x><y><z>"
    var vmLazy = initRegexVM(compile(r"<.+?>"))
    let m = vmLazy.find(src)
    check m.matched
    # shortest possible <.+?> match is length 3: <x>
    check (m.stop - m.start) == 3

  test "greedy .+ spans whole string between first < and last >":
    let src = "<a><b><c>"
    var vmGreedy = initRegexVM(compile(r"<.+>"))
    let m = vmGreedy.find(src)
    check m.matched
    check m.start == 0
    check m.stop == src.len

  test "lazy a*? prefers zero width at start":
    # a*? inside ^a*?b$ should still match "b" via backtracking
    var vm = initRegexVM(compile(r"^a*?b$"))
    check vm.match("b").matched
    check vm.match("aaab").matched
    check not vm.match("aaa").matched

  test "lazy quantifier on digits":
    # \d+? should match exactly one digit at a time
    var vm = initRegexVM(compile(r"\d+?"))
    let ms = vm.findAll("123")
    # each match should be length 1
    for m in ms:
      check (m.stop - m.start) == 1

suite "Negated char class – [^x] basics":
  test "[^a] matches non-a char":
    var vm = initRegexVM(compile(r"[^a]"))
    check vm.match("b").matched
    check not vm.match("a").matched

  test "[^\\n] matches any char except newline":
    var vm = initRegexVM(compile(r"[^\n]"))
    check vm.match("x").matched
    check vm.match("/").matched
    check not vm.match("\n").matched

  test "[^\\n]* matches empty string":
    var vm = initRegexVM(compile(r"^[^\n]*$"))
    check vm.match("").matched

  test "[^\\n]* matches string without newline":
    var vm = initRegexVM(compile(r"^[^\n]*$"))
    check vm.match("hello world").matched
    check vm.match("// inline comment").matched

  test "[^\\n]* does not match string with newline":
    var vm = initRegexVM(compile(r"^[^\n]*$"))
    check not vm.match("hello\nworld").matched

  test "[^\\n]+ requires at least one non-newline":
    var vm = initRegexVM(compile(r"^[^\n]+$"))
    check not vm.match("").matched
    check vm.match("x").matched

suite "Line comment pattern – //[^\\n]*":
  test "compile does not raise":
    let prog = compile(r"//[^\n]*")
    check prog.instrs.len > 0

  test "negated class [^\\n] stored as negated":
    let prog = compile(r"[^\n]")
    check prog.classes.len == 1
    check prog.classes[0].negated

  test "match anchored //[^\\n]* on bare comment":
    var vm = initRegexVM(compile(r"^//[^\n]*$"))
    check vm.match("// inline comment").matched
    check vm.match("//").matched
    check vm.match("// foo bar baz").matched

  test "find //[^\\n]* in line with prefix code":
    var vm = initRegexVM(compile(r"//[^\n]*"))
    let src = "int x = 1; // inline comment"
    let m = vm.find(src)
    check m.matched
    check substr(src, m) == "// inline comment"

  test "find // at start of line":
    var vm = initRegexVM(compile(r"//[^\n]*"))
    let src = "// full line comment"
    let m = vm.find(src)
    check m.matched
    check substr(src, m) == "// full line comment"

  test "find // with empty comment body":
    var vm = initRegexVM(compile(r"//[^\n]*"))
    let src = "int x = 0; //"
    let m = vm.find(src)
    check m.matched
    check substr(src, m) == "//"

  test "find // stops at newline":
    var vm = initRegexVM(compile(r"//[^\n]*"))
    let src = "// comment\nint x;"
    let m = vm.find(src)
    check m.matched
    check substr(src, m) == "// comment"

  test "findAll collects multiple line comments":
    var vm = initRegexVM(compile(r"//[^\n]*"))
    let src = "// first\nint x; // second\n// third"
    let ms = vm.findAll(src)
    check ms.len == 3
    check substr(src, ms[0]) == "// first"
    check substr(src, ms[1]) == "// second"
    check substr(src, ms[2]) == "// third"

  test "no match when no // present":
    var vm = initRegexVM(compile(r"//[^\n]*"))
    check not vm.find("int x = 1;").matched

suite "Slash literal – matching / in patterns":
  test "single / matches":
    var vm = initRegexVM(compile(r"/"))
    check vm.match("/").matched
    check not vm.match("a").matched

  test "double // matches":
    var vm = initRegexVM(compile(r"//"))
    check vm.match("//").matched
    check not vm.match("/").matched

  test "find // in string":
    var vm = initRegexVM(compile(r"//"))
    let m = vm.find("int x; // comment")
    check m.matched
    check m.start == 7

suite "Negated class with escape sequences":
  test "[^\\t] does not match tab":
    var vm = initRegexVM(compile("[^\\t]"))
    check vm.match("a").matched
    check not vm.match("\t").matched

  test "[^\\s] matches non-whitespace":
    var vm = initRegexVM(compile(r"^[^\s]+$"))
    check vm.match("hello").matched
    check not vm.match("hel lo").matched

  test "[^0-9] matches non-digit":
    var vm = initRegexVM(compile(r"^[^0-9]+$"))
    check vm.match("abc").matched
    check not vm.match("abc1").matched

#
# VM – C-header patterns smoke tests
#

suite "VM – C-header pattern smoke tests":
  test "typedef pattern matches":
    var vm = initRegexVM(compile(r"typedef\s+\w+\s+\w+"))
    check vm.find("typedef unsigned int uint32_t;").matched

  test "struct pattern matches":
    var vm = initRegexVM(compile(r"struct\s+[a-zA-Z_]\w*"))
    check vm.find("struct MyStruct {").matched

  test "enum pattern matches":
    var vm = initRegexVM(compile(r"enum\s+[a-zA-Z_]\w*"))
    check vm.find("enum Color { RED, GREEN };").matched

  test "define pattern matches":
    var vm = initRegexVM(compile(r"#define\s+\w+"))
    check vm.find("#define MAX_SIZE 1024").matched

  test "hex literal in code":
    var vm = initRegexVM(compile(r"0[xX][0-9a-fA-F]+"))
    check vm.find("return 0xFF;").matched

  test "pointer pattern matches":
    var vm = initRegexVM(compile(r"\w+\s*\*+\s*\w+"))
    check vm.find("int* ptr = NULL;").matched

  test "pointer pattern across newline":
    # star-anchored scan must backscan through \n in \s*
    var vm = initRegexVM(compile(r"\w+\s*\*+\s*\w+"))
    let m = vm.find("foo\n* bar")
    check m.matched
    check groupStr(m, "foo\n* bar", 0) == "foo\n* bar"

  test "pointer pattern findAll count":
    var vm = initRegexVM(compile(r"\w+\s*\*+\s*\w+"))
    let ms = vm.findAll("int* ptr; char* q; x=1;")
    check ms.len == 2
    check groupStr(ms[0], "int* ptr; char* q; x=1;", 0) == "int* ptr"
    check groupStr(ms[1], "int* ptr; char* q; x=1;", 0) == "char* q"

  test "const pointer pattern":
    var vm = initRegexVM(compile(r"const\s+\w+\s*\*"))
    check vm.find("const char* name = NULL;").matched

  test "identifier pattern does not match leading digit":
    var vm = initRegexVM(compile(r"^[a-zA-Z_]\w*$"))
    check vm.match("_myVar").matched
    check vm.match("MyType").matched
    check not vm.match("1bad").matched

  test "macro pattern upper case":
    var vm = initRegexVM(compile(r"[A-Z_][A-Z0-9_]{2,}"))
    check vm.find("MAX_BUFFER_SIZE").matched
    let ms = vm.findAll("#define MAX_SIZE 1024")
    check ms.len >= 1

suite "VM – complex regex syntax":
  test "nested groups and alternation":
    var vm = initRegexVM(compile(r"((foo|bar)+)-(\d{2,4})"))
    let m = vm.find("foobarfoo-123")
    check m.matched
    check substr("foobarfoo-123", m) == "foobarfoo-123"

  test "lookalike non-capturing group (should treat as normal group)":
    var vm = initRegexVM(compile(r"(?:abc)"))
    check vm.match("abc").matched
    check not vm.match("ab").matched
    ## no capture slots consumed
    check compile(r"(?:abc)").numCaptures == 0

  test "non-capturing group does not affect capture index":
    ## (?:x)(y) — only one capture group
    check compile(r"(?:x)(y)").numCaptures == 1

  test "escaped metacharacters":
    var vm = initRegexVM(compile(r"\.\*\+\?\|\(\)\[\]\{\}\\"))
    check vm.match(".*+?|()[]{}\\").matched

  test "hex class ranges":
    var vm = initRegexVM(compile(r"[a-fA-F0-9]"))
    check vm.match("A").matched
    check vm.match("5").matched
    check not vm.match("g").matched

  test "negated character class with range":
    var vm = initRegexVM(compile(r"[^a-z0-9]"))
    check vm.match("Z").matched
    check not vm.match("a").matched
    check not vm.match("5").matched

  test "dot matches any except newline":
    var vm = initRegexVM(compile(r"."))
    check vm.match("x").matched
    check not vm.match("\n").matched

  test "anchors ^ and $":
    var vm = initRegexVM(compile(r"^abc$"))
    check vm.match("abc").matched
    check not vm.match(" abc").matched
    check not vm.match("abc ").matched

  test "multiple quantifiers":
    var vm = initRegexVM(compile(r"(ab){2,4}"))
    check vm.match("abab").matched
    check vm.match("ababab").matched
    check not vm.match("ab").matched

  test "optional group":
    var vm = initRegexVM(compile(r"foo(bar)?baz"))
    check vm.match("foobarbaz").matched
    check vm.match("foobaz").matched

  test "alternation with different lengths":
    var vm = initRegexVM(compile(r"cat|caterpillar|car"))
    check vm.match("cat").matched
    check vm.match("caterpillar").matched
    check vm.match("car").matched
    check not vm.match("ca").matched

  test "escaped \\u is a Unicode codepoint escape":
    ## \u1234 is U+1234 (UTF-8 E1 88 B4), not literal 'u' + digits
    var vm = initRegexVM(compile(r"\u1234"))
    check vm.match("\u1234").matched
    check not vm.match("u1234").matched
    check not vm.match("1234").matched

  test "long pattern with many branches":
    var vm = initRegexVM(compile(r"one|two|three|four|five|six|seven|eight|nine|ten"))
    check vm.match("seven").matched
    check not vm.match("eleven").matched

  test "greedy vs lazy quantifier with nested groups":
    var vm = initRegexVM(compile(r"a(bc+)+?d"))
    check vm.match("abccd").matched
    check not vm.match("ad").matched

  test "complex email-like pattern":
    var vm = initRegexVM(compile(r"[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}"))
    check vm.match("user.name+tag@domain.co.uk").matched
    check not vm.match("not-an-email").matched

  test "hex color code":
    var vm = initRegexVM(compile(r"#[0-9a-fA-F]{6}"))
    check vm.match("#1a2b3c").matched
    check not vm.match("#1a2b3").matched

  test "ip address pattern":
    var vm = initRegexVM(compile(r"\d{1,3}(\.\d{1,3}){3}"))
    check vm.match("192.168.1.1").matched
    check not vm.match("999.999.999.9999").matched

  test "nested alternation and quantifiers":
    var vm = initRegexVM(compile(r"(foo|bar){2,3}baz"))
    check vm.match("foobarfoo baz".replace(" ", "")).matched
    check not vm.match("foobaz").matched


#
# VM – capture groups
#
suite "VM – capture groups":
  test "groupCount is 0 for no-capture pattern":
    let m = vm.find(r"\d+", "abc 123")
    check m.matched
    check m.groupCount == 0

  test "groupCount matches number of groups":
    let m = vm.find(r"(\d+)", "abc 123")
    check m.matched
    check m.groupCount == 1

  test "groupCount 3 groups":
    let m = vm.find(r"(\w+)@(\w+)\.(\w+)", "user@example.com")
    check m.matched
    check m.groupCount == 3

  test "group(0) is whole match":
    let src = "price: 42"
    let m = vm.find(r"\d+", src)
    check m.matched
    let g = m.group(0)
    check g.matched
    check g.str(src) == "42"

  test "groupStr(0) whole match":
    let src = "hello world"
    let m = vm.find(r"\w+", src)
    check m.groupStr(src, 0) == "hello"

  test "single capture group":
    let src = "foo bar"
    let m = vm.find(r"(\w+)", src)
    check m.matched
    check m.groupStr(src, 1) == "foo"

  test "two capture groups":
    let src = "2024-01"
    let m = vm.find(r"(\d{4})-(\d{2})", src)
    check m.matched
    check m.groupStr(src, 1) == "2024"
    check m.groupStr(src, 2) == "01"

  test "three capture groups – email":
    let src = "user@example.com"
    let m = vm.find(r"(\w+)@(\w+)\.(\w+)", src)
    check m.matched
    check m.groupStr(src, 1) == "user"
    check m.groupStr(src, 2) == "example"
    check m.groupStr(src, 3) == "com"

  test "groups() returns all captures as seq":
    let src = "user@example.com"
    let m = vm.find(r"(\w+)@(\w+)\.(\w+)", src)
    check m.matched
    let gs = m.groups(src)
    check gs.len == 3
    check gs[0] == "user"
    check gs[1] == "example"
    check gs[2] == "com"

  test "allGroups() index 0 is whole match":
    let src = "user@example.com"
    let m = vm.find(r"(\w+)@(\w+)", src)
    check m.matched
    let gs = m.allGroups(src)
    check gs.len == 3           # [0]=whole, [1]=user, [2]=example
    check gs[0].str(src) == "user@example"
    check gs[1].str(src) == "user"
    check gs[2].str(src) == "example"

  test "eachGroup iterator yields index and text":
    let src = "2024-12-31"
    let m = vm.find(r"(\d{4})-(\d{2})-(\d{2})", src)
    check m.matched
    var pairs: seq[(int, string)]
    for idx, txt in m.eachGroup(src):
      pairs.add((idx, txt))
    check pairs.len == 3
    check pairs[0] == (1, "2024")
    check pairs[1] == (2, "12")
    check pairs[2] == (3, "31")

  test "optional group not matched is empty string":
    let src = "foobaz"
    let m = vm.find(r"foo(bar)?baz", src)
    check m.matched
    check m.groupStr(src, 1) == ""
    let g = m.group(1)
    check not g.matched

  test "optional group matched is non-empty":
    let src = "foobarbaz"
    let m = vm.find(r"foo(bar)?baz", src)
    check m.matched
    check m.groupStr(src, 1) == "bar"
    check m.group(1).matched

  test "nested groups outer and inner":
    let src = "abcabc"
    let m = vm.find(r"((abc){2})", src)
    check m.matched
    check m.groupStr(src, 1) == "abcabc"  # outer
    check m.groupStr(src, 2) == "abc"     # inner (last iteration)

  test "group CaptureGroup start/stop positions":
    let src = "---42---"
    let m = vm.find(r"(\d+)", src)
    check m.matched
    let g = m.group(1)
    check g.matched
    check g.start == 3
    check g.stop  == 5
    check src[g.start ..< g.stop] == "42"

  test "non-capturing group does not create capture slot":
    let src = "foobar"
    let m = vm.find(r"(?:foo)(bar)", src)
    check m.matched
    check m.groupCount == 1
    check m.groupStr(src, 1) == "bar"

  test "alternation in capture group":
    let src = "color"
    let m = vm.find(r"(colour|color)", src)
    check m.matched
    check m.groupStr(src, 1) == "color"

  test "repeated group keeps last match":
    let src = "abcabcabc"
    let m = vm.find(r"(abc)+", src)
    check m.matched
    # group(1) holds the last iteration of (abc)
    check m.groupStr(src, 1) == "abc"

  test "out-of-range group returns unmatched":
    let src = "hello"
    let m = vm.find(r"\w+", src)
    check m.matched
    let g = m.group(99)
    check not g.matched
    check g.str(src) == ""

  test "groupCount is 0 for no-capture pattern":
    let m = vm.find(r"\d+", "abc 123")
    check m.matched
    check m.groupCount == 0

  test "groupCount matches number of groups":
    let m = vm.find(r"(\d+)", "abc 123")
    check m.matched
    check m.groupCount == 1


  test "out-of-range group returns unmatched":
    let src = "hello"
    let m = vm.find(r"\w+", src)
    check m.matched
    let g = m.group(99)
    check not g.matched
    check g.str(src) == ""

  # --- Added tests for named groups (Python (?P<name>) and PCRE (?<name>)) ---
  test "python-style named group (?P<name>...) creates capture slot":
    var vm = initRegexVM(compile(r"/dashboard/categories/(?P<id>[0-9]+)$"))
    let src = "/dashboard/categories/123"
    let m = vm.find(src)
    check m.matched
    check m.groupCount == 1
    check m.groupStr(src, 1) == "123"

  test r"\/ matches literal /":
    var vm = initRegexVM(compile(r"\/"))
    check vm.match("/").matched
    check not vm.match("a").matched

  test r"python-style named group with literal / in pattern":
    var vm = initRegexVM(compile(r"\/user\/(?P<id>[0-9]+)$"))
    let src = "/user/42"
    let m = vm.find(src)
    check m.matched
    check m.groupCount == 1
    check m.groupStr(src, 1) == "42"

  test "pcre-style named group (?<name>...) creates capture slots in order":
    var vm = initRegexVM(compile(r"(?<user>\w+)-(?<domain>\w+)"))
    let src = "alice-web"
    let m = vm.find(src)
    check m.matched
    check m.groupCount == 2
    check m.groupStr(src, 1) == "alice"
    check m.groupStr(src, 2) == "web"

  test "mixed named and unnamed groups preserve left-to-right indexing":
    var vm = initRegexVM(compile(r"(\d+)-(?P<name>\w+)-(\w+)"))
    let src = "42-joe-x"
    let m = vm.find(src)
    check m.matched
    check m.groupCount == 3
    check m.groupStr(src, 1) == "42"
    check m.groupStr(src, 2) == "joe"
    check m.groupStr(src, 3) == "x"


suite "Other Patterns":

  test "slug pattern":
    var vm = initRegexVM(compile(r"[0-9A-Za-z-_]+"))
    check vm.match("valid-slug").matched
    check vm.match("slug123").matched
    check not vm.match("invalid/slug").matched
    check not vm.match("slug!").matched

  test "anySlug pattern":
    var vm = initRegexVM(compile(r"[0-9A-Za-z-_/]+"))
    check vm.match("valid/slug").matched
    check vm.match("slug_123").matched
    check not vm.match("slug!").matched

  test "alphaSlug pattern":
    var vm = initRegexVM(compile(r"[A-Za-z-_]+"))
    check vm.match("alpha-slug").matched
    check not vm.match("slug123").matched
    check not vm.match("slug/invalid").matched

  test "uuid pattern":
    var vm = initRegexVM(compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"))
    check vm.match("123e4567-e89b-12d3-a456-426614174000").matched
    check not vm.match("123e4567e89b12d3a456426614174000").matched
    check not vm.match("invalid-uuid").matched

  test "hex pattern":
    var vm = initRegexVM(compile(r"[0-9a-fA-F]+"))
    check vm.match("deadbeef").matched
    check vm.match("123ABC").matched
    check not vm.match("invalid_hex").matched

  test "word pattern":
    var vm = initRegexVM(compile(r"\w+"))
    check vm.match("word123").matched
    check vm.match("_underscore").matched
    check not vm.match("invalid word").matched

  test "wordWithDots pattern":
    var vm = initRegexVM(compile(r"[\w\.]+"))
    check vm.match("word.with.dots").matched
    check vm.match("valid.word").matched
    check not vm.match("invalid!word").matched

  test "any pattern":
    var vm = initRegexVM(compile(r".+"))
    check vm.match("any string").matched
    check vm.match("123").matched
    check not vm.match("").matched

  test "id pattern":
    var vm = initRegexVM(compile(r"[0-9]+"))
    check vm.match("12345").matched
    check not vm.match("id123").matched
    check not vm.match("abc").matched

  test "version pattern":
    var vm = initRegexVM(compile(r"\d+\.\d+\.\d+"))
    check vm.match("1.0.0").matched
    check vm.match("2.5.3").matched
    check not vm.match("invalid_version").matched
    check not vm.match("1.0").matched

  test "date pattern":
    var vm = initRegexVM(compile(r"\d{4}-\d{2}-\d{2}"))
    check vm.match("2024-01-31").matched
    check not vm.match("2024-1-31").matched
    check not vm.match("invalid_date").matched

  test "time pattern":
    var vm = initRegexVM(compile(r"\d{2}:\d{2}:\d{2}"))
    check vm.match("23:59:59").matched
    check not vm.match("23:59").matched
    check not vm.match("invalid_time").matched
  
  test "datetime pattern":
    var vm = initRegexVM(compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}"))
    check vm.match("2024-01-31T23:59:59").matched
    check not vm.match("2024-01-31 23:59:59").matched
    check not vm.match("invalid_datetime").matched

  test "slug with optional version":
    var vm = initRegexVM(compile(r"[0-9A-Za-z-_]+(?:-\d+\.\d+\.\d+)?"))
    check vm.match("valid-slug").matched
    check vm.match("valid-slug-1.0.0").matched
    check not vm.match("invalid-slug-1.0").matched
    check not vm.match("invalid slug").matched
suite "Match Iteration":
  test "matches iterator agrees with findAll":
    var vm = initRegexVM(compile(r"\d+"))
    var count = 0
    for m in vm.matches("a1 b22 c333"):
      inc count
      check m.matched
    check count == vm.findAll("a1 b22 c333").len
    check count == 3
    var n = 0
    for m in matches(r"\d+", "1 22 333"):
      inc n
    check n == 3

suite "P0 conformance – escapes and quantifiers":
  test "hex escapes":
    check match(r"\x41", "A").matched
    check not match(r"\x41", "x41").matched
    check match(r"\x41\x42", "AB").matched
    check match(r"[\x41-\x43]", "B").matched
    check not match(r"[\x41-\x43]", "D").matched
    check match(r"\x{263A}", "☺").matched
    check match(r"\x00", "\0").matched

  test "unicode escapes":
    check match(r"\u0041", "A").matched
    check match(r"\u{41}", "A").matched
    check match(r"\U00000041", "A").matched
    check match(r"\U{1F600}", "😀").matched
    check match(r"\u00E9", "é").matched

  test "control escapes":
    check match(r"\a", "\a").matched
    check match(r"\e", "\e").matched
    check match(r"\f", "\f").matched
    check match(r"\v", "\v").matched
    check match(r"\0", "\0").matched
    check match(r"\012", "\n").matched
    check match(r"[\b]", "\b").matched
    check not match(r"[\b]", "b").matched

  test "unsupported escapes are errors, not literals":
    expect(OpenParserRegexError): discard compile(r"\q")
    expect(OpenParserRegexError): discard compile(r"\A")
    expect(OpenParserRegexError): discard compile(r"\z")
    expect(OpenParserRegexError): discard compile(r"\p{L}")
    expect(OpenParserRegexError): discard compile(r"\1")
    expect(OpenParserRegexError): discard compile(r"\x4")
    expect(OpenParserRegexError): discard compile(r"\xZZ")
    expect(OpenParserRegexError): discard compile(r"\x{}")
    expect(OpenParserRegexError): discard compile(r"\x{110000}")
    expect(OpenParserRegexError): discard compile(r"\uD800")
    expect(OpenParserRegexError): discard compile(r"\u12")

  test "escaped punctuation still matches literally":
    check match(r"a\.b", "a.b").matched
    check match(r"\(x\)", "(x)").matched
    check match(r"a\/b", "a/b").matched
    check match(r"\*", "*").matched

  test "quantifier bounds are validated":
    expect(OpenParserRegexError): discard compile(r"a{2,1}")
    expect(OpenParserRegexError): discard compile(r"a{100001}")
    expect(OpenParserRegexError): discard compile(r"a{0,100001}")
    expect(OpenParserRegexError): discard compile(r"a{99999999999999999999}")
    expect(OpenParserRegexError): discard compile(r"(a{1000}){1000}")
    check match(r"a{3}", "aaa").matched
    check match(r"a{100000}", "a".repeat(100000)).matched

  test "empty branches and groups":
    check match(r"a|", "").matched
    check match(r"|a", "").matched
    check match(r"()", "").matched
    check match(r"(a|)", "").matched
    check match(r"x(|y)z", "xz").matched
    check match(r"x(|y)z", "xyz").matched
    expect(OpenParserRegexError): discard compile("")

  test "findAll terminates and advances on empty matches":
    proc spans(pat, input: string): seq[tuple[start, stop: int]] =
      for m in findAll(pat, input):
        result.add((m.start, m.stop))
    check spans(r"a*", "baab") == @[(0, 0), (1, 3), (3, 3), (4, 4)]
    check spans(r"x*", "") == @[(0, 0)]
    check spans(r"\d*", "ab") == @[(0, 0), (1, 1), (2, 2)]
    check spans(r"a*?", "bb") == @[(0, 0), (1, 1), (2, 2)]
    check spans(r"a|", "ba") == @[(0, 0), (1, 2), (2, 2)]

suite "Flags – RegexOptions and inline (?flags)":
  test "caseInsensitive option folds literals and classes":
    let ci = RegexOptions(caseInsensitive: true)
    check match(r"hello", "HELLO", ci).matched
    check match(r"[a-f]+", "ABEF", ci).matched
    check not match(r"[^a]", "A", ci).matched
    check match(r"[^a]", "b", ci).matched
    check not match(r"hello", "HELLO").matched
    let m = find(r"[a-f]+", "xxABEFxx", ci)
    check m.matched and m.start == 2 and m.stop == 6

  test "dotAll option lets . match newline":
    let s = RegexOptions(dotAll: true)
    check match(r"a.b", "a\nb", s).matched
    check not match(r"a.b", "a\nb").matched
    check match(r"(?s)<.+>", "<a\nb>").matched
    check not match(r"<.+>", "<a\nb>").matched

  test "multiLine option anchors at line boundaries":
    let ml = RegexOptions(multiLine: true)
    let m1 = find(r"^b", "a\nb", ml)
    check m1.matched and m1.start == 2
    let m2 = find(r"a$", "a\nb", ml)
    check m2.matched and m2.start == 0 and m2.stop == 1
    check not find(r"^b", "a\nb", defaultRegexOptions()).matched
    check not find(r"a$", "a\nb", defaultRegexOptions()).matched
    let all = findAll(r"(?m)^(\w+)", "zz\nabc")
    check all.len == 2
    check all[0].groupStr("zz\nabc", 1) == "zz"
    check all[1].groupStr("zz\nabc", 1) == "abc"

  test "extended option ignores whitespace and comments":
    let x = RegexOptions(extended: true)
    check match("a b\tc", "abc", x).matched
    check match("a # comment\nb", "ab", x).matched
    check match(r"(?x)[a ]+b", "a b").matched
    check match(r"(?x)a\ b", "a b").matched
    check not match("a b", "ab").matched

  test "inline (?i) and scoped (?i:...)":
    check match(r"(?i)hello", "HELLO").matched
    check match(r"(?i:HELLO)world", "HELLOworld").matched
    check not match(r"(?i:HELLO)world", "HELLOWorld").matched
    check match(r"(a(?i)b)c", "aBc").matched
    check not match(r"(a(?i)b)c", "aBC").matched

  test "inline negation (?-i) and combinations":
    check match(r"(?i)ab(?-i)cd", "ABcd").matched
    check not match(r"(?i)ab(?-i)cd", "ABcD").matched
    check match(r"a(?s).b", "a\nb").matched
    check find(r"(?m)^b", "a\nb", defaultRegexOptions()).matched
    check match(r"(?is)HELLO.WORLD", "hello\nworld").matched
    check match("(?x)a b # hi\nc", "abc").matched

  test "flags stay sound with literal-prefix patterns":
    let ci = RegexOptions(caseInsensitive: true)
    let m = find(r"Hello\s+\w+", "say HELLO world", ci)
    check m.matched and m.start == 4 and m.stop == 15
    check find(r"define\s+\w+", "x DEFINE foo", ci).matched

  test "unsupported group syntax is an error":
    expect(OpenParserRegexError): discard compile(r"(?q)x")
    expect(OpenParserRegexError): discard compile(r"(?i")
    expect(OpenParserRegexError): discard compile(r"(?=a")
    # (?!...) and (?=...) are supported lookahead (see Lookahead suite);
    # atomic groups (?>...) remain an error:
    expect(OpenParserRegexError): discard compile(r"(?P=name)")
    expect(OpenParserRegexError): discard compile(r"(?i--m)a")

suite "API – replace, split, isMatch, offsets, quoteMeta":
  test "replace with numbered and whole-match templates":
    var rvm = initRegexVM(compile(r"(\d{4})-(\d{2})"))
    check rvm.replace("2024-01-15", "$2/$1") == "01/2024-15"
    check rvm.replace("2024-01", "[$0]") == "[2024-01]"
    check rvm.replace("2024-01", "$$") == "$"
    rvm.closeRegexVM()
    check replace(r"\w+", "hi there", "[$0]",
                  defaultRegexOptions()) == "[hi] [there]"

  test "replace with named and braced templates":
    var rvm = initRegexVM(compile(r"(?P<y>\d{4})-(?P<m>\d{2})"))
    check rvm.replace("2024-01", "${m}/${y}") == "01/2024"
    check rvm.replace("2024-01", "${1}") == "2024"
    rvm.closeRegexVM()

  test "replace with backslash digit form":
    var rvm = initRegexVM(compile(r"(\w+)@(\w+)"))
    check rvm.replace("user@host", r"\2@\1") == "host@user"
    check rvm.replace("user@host", r"\\") == "\\"
    rvm.closeRegexVM()

  test "replace expands unmatched optional groups to empty":
    var rvm = initRegexVM(compile(r"a(b)?"))
    check rvm.replace("a ab", "<$1>") == "<> <b>"
    rvm.closeRegexVM()

  test "replace with proc replacer":
    var rvm = initRegexVM(compile(r"\w+"))
    let outp = rvm.replace("ab cd", proc(m: MatchResult, input: string): string =
      "(" & m.groupStr(input, 0) & ")")
    check outp == "(ab) (cd)"
    rvm.closeRegexVM()

  test "replaceFirst replaces only the first match":
    var rvm = initRegexVM(compile(r"\d+"))
    check rvm.replaceFirst("a1 b22", "X") == "aX b22"
    check rvm.replaceFirst("no digits", "X") == "no digits"
    rvm.closeRegexVM()

  test "invalid replacement templates are errors":
    var rvm = initRegexVM(compile(r"(a)"))
    expect(OpenParserRegexError): discard rvm.replace("a", "$2")
    expect(OpenParserRegexError): discard rvm.replace("a", "${nope}")
    expect(OpenParserRegexError): discard rvm.replace("a", "$")
    expect(OpenParserRegexError): discard rvm.replace("a", "${1")
    expect(OpenParserRegexError): discard rvm.replace("a", "$x")
    rvm.closeRegexVM()

  test "split keeps empty pieces and honors maxsplit":
    var rvm = initRegexVM(compile(","))
    check rvm.split("a,b,,c") == @["a", "b", "", "c"]
    check rvm.split("a,b,") == @["a", "b", ""]
    check rvm.split(",a") == @["", "a"]
    check rvm.split("a,b,c", 1) == @["a", "b,c"]
    check rvm.split("abc") == @["abc"]
    rvm.closeRegexVM()
    check regexSplit(r"\s+", "a  b c") == @["a", "b", "c"]

  test "isMatch and fullMatch":
    check isMatch(r"b", "abc")
    check not isMatch(r"^b", "abc")
    check fullMatch(r"a.c", "abc")
    check not fullMatch(r"b", "abc")
    var rvm = initRegexVM(compile(r"\d+"))
    check rvm.isMatch("a1")
    check not rvm.fullMatch("a1")
    rvm.closeRegexVM()

  test "find and findAll from an offset":
    var rvm = initRegexVM(compile(r"\d+"))
    let m = rvm.find("a1 b22", 2)
    check m.matched and m.start == 4 and m.stop == 6
    check not rvm.find("a1", 99).matched
    check rvm.findAll("a1 b22 c333", 2).len == 2
    rvm.closeRegexVM()
    var avm = initRegexVM(compile(r"^b"))
    check not avm.find("a\nb", 2).matched   # ^ is absolute, not offset-relative
    avm.closeRegexVM()

  test "quoteMeta round-trips literal text":
    for s in ["a+b.c", "cost $5 (x) [y]", "a,b:c-d_e", "*star*"]:
      check match(quoteMeta(s), s).matched
    check match(quoteMeta("a\nb"), "a\nb").matched
    check not match(quoteMeta("a+b"), "aab").matched
    check quoteMeta("a+b") == r"a\+b"

  test "bare comma is a literal":
    check match(",", ",").matched
    check match(r"a,b", "a,b").matched

  test "named groups are stored on the program":
    let prog = compile(r"(?P<year>\d{4})-(\d{2})")
    check prog.groupNames == @["year", ""]
    check prog.groupName("year") == 1
    check prog.groupName("nope") == -1

  test "tryCompile reports errors without raising":
    let good = tryCompile(r"\d+")
    check good.ok
    var gvm = initRegexVM(good.prog)
    check gvm.find("a1").matched
    gvm.closeRegexVM()
    let bad = tryCompile(r"(?x")
    check not bad.ok
    check bad.error != nil
    check bad.error.line == 1
    check bad.error.col >= 1
    check bad.error.pos >= 0

  test "compile errors carry structured position fields":
    var caught = false
    try:
      discard compile(r"\q")
    except OpenParserRegexError as e:
      caught = true
      check e.line == 1
      check e.col >= 1
      check e.pos >= 0
      check e.msg.len > 0
    check caught

suite "Lookahead – (?=...) and (?!...)":
  test "positive lookahead is zero-width":
    let m = find(r"(?=\d)\w+", "abc123", defaultRegexOptions())
    check m.matched and m.start == 3 and m.stop == 6
    check match(r"a(?=b)b", "ab").matched
    check not match(r"a(?=b)c", "ac").matched
    check match(r"x(?=$)", "x").matched

  test "negative lookahead":
    check match(r"a(?!b).", "ac").matched
    check not match(r"a(?!b).", "ab").matched
    check find(r"\w+(?!@)", "wow!", defaultRegexOptions()).matched

  test "trailing-context idiom":
    let m = find(r"\w+(?=!)", "wow!zion", defaultRegexOptions())
    check m.matched and m.start == 0 and m.stop == 3
    let all = findAll(r"\d+(?=px)", "100px 50em 200px")
    check all.len == 2
    check all[0].start == 0 and all[0].stop == 3
    check all[1].start == 11 and all[1].stop == 14

  test "captures inside positive lookahead persist":
    let m = find(r"(?=(\d+))\d", "123", defaultRegexOptions())
    check m.matched
    check m.groupStr("123", 1) == "123"
    let ml = find(r"(?=(\d+?))\d", "123", defaultRegexOptions())
    check ml.matched
    check ml.groupStr("123", 1) == "1"

  test "captures inside negative lookahead do not participate":
    let m = match(r"(?!(a))b", "b")
    check m.matched
    check not m.group(1).matched
    check m.groupStr("b", 1) == ""

  test "nested lookahead and flags inside":
    check match(r"(?=(?=a)a)a", "a").matched
    check match(r"(?i)(?=HELLO)hello", "HELLO").matched
    check find(r"(?m)(?=^b)b", "a\nb", defaultRegexOptions()).matched
    check not find(r"(?=^b)b", "a\nb", defaultRegexOptions()).matched

  test "quantified lookahead terminates on empty loops":
    var spans: seq[tuple[start, stop: int]] = @[]
    for m in findAll(r"(?=a)*", "aa"):
      spans.add((m.start, m.stop))
    check spans == @[(0, 0), (1, 1), (2, 2)]

  test "lookahead is zero-width for replace and split":
    var rvm = initRegexVM(compile(r"\d+(?=px)"))
    check rvm.replace("100px 50em", "N") == "Npx 50em"
    rvm.closeRegexVM()
    check regexSplit(r"\d+(?=px)", "100px") == @["", "px"]

  test "atomic groups are supported (see Atomic suite)":
    check match(r"(?>a)", "a").matched

suite "Character classes – POSIX and nested":
  test "POSIX classes":
    check match(r"[[:alpha:]]+", "abcXYZ").matched
    check not match(r"[[:alpha:]]+", "abc1").matched
    check match(r"[[:digit:]]", "7").matched
    check match(r"[[:space:]]", "\t").matched
    check match(r"[[:punct:]]", "!").matched
    check not match(r"[[:punct:]]", "a").matched
    check match(r"[[:cntrl:]]", "\x01").matched
    check match(r"[[:blank:]]", " ").matched
    check match(r"[[:word:]]+", "a_9").matched
    check match(r"[[:xdigit:]]+", "aF9").matched
    check match(r"[[:upper:]]", "A").matched
    check match(r"[[:lower:]]", "a").matched
    check match(r"[[:alnum:]]+", "a1").matched
    check not match(r"[[:graph:]]", " ").matched
    check match(r"[[:print:]]", " ").matched

  test "negated POSIX classes":
    check match(r"[[:^digit:]]+", "abc").matched
    check not match(r"[[:^digit:]]", "5").matched
    check match(r"[^[:digit:]]", "x").matched
    check not match(r"[^[:digit:]]", "5").matched

  test "POSIX class errors on unknown names":
    expect(OpenParserRegexError): discard compile(r"[[:foo:]]")
    expect(OpenParserRegexError): discard compile(r"[[:alpha]")

  test "nested classes flatten as union":
    check match(r"[a-f[0-9]]+", "a9f3").matched
    check not match(r"[a-f[0-9]]", "g").matched
    check match(r"[[abc]]", "b").matched
    check match(r"[[[a]]]", "a").matched
    check match(r"[^b[c]]", "a").matched
    check not match(r"[^b[c]]", "c").matched
    check not match(r"[^b[c]]", "b").matched

  test "negated nested class contributes complement":
    check match(r"[a[^b]]", "c").matched
    check match(r"[a[^b]]", "a").matched
    check not match(r"[a[^b]]", "b").matched

  test "posix and nested classes with flags and quantifiers":
    check match(r"[[:alpha:]]+", "AbC").matched
    check match(r"(?i)[[:upper:]]+", "abc").matched
    var rvm = initRegexVM(compile(r"[[:digit:]]+"))
    check rvm.find("ab12cd").stop == 4
    rvm.closeRegexVM()

suite "Anchors – $ before trailing newline":
  test "non-multiline $ matches before a final newline":
    let m1 = find(r"a$", "a\n", defaultRegexOptions())
    check m1.matched and m1.start == 0 and m1.stop == 1
    check not find(r"a$", "a\r\n", defaultRegexOptions()).matched
    check find(r"\r$", "a\r\n", defaultRegexOptions()).matched
    check find(r"world$", "hello world\n",
               defaultRegexOptions()).stop == 11
    check match(r"a$", "a").matched
    check match(r"a\n?$", "a\n").matched

  test "non-multiline $ does not match elsewhere":
    check not find(r"a$", "a\n\n", defaultRegexOptions()).matched
    check not find(r"a$", "a\r", defaultRegexOptions()).matched
    check not find(r"a$", "a\nb", defaultRegexOptions()).matched
    check not find(r"a$", "a\rb", defaultRegexOptions()).matched

  test "multiline $ still matches before any newline":
    check find(r"(?m)a$", "a\n\nb", defaultRegexOptions()).matched

suite "Lookbehind – (?<=...) and (?<!...) fixed width":
  test "positive lookbehind":
    let m = find(r"(?<=a)b", "ab", defaultRegexOptions())
    check m.matched and m.start == 1 and m.stop == 2
    check not find(r"(?<=a)b", "cb", defaultRegexOptions()).matched
    check not find(r"(?<=a)b", "b", defaultRegexOptions()).matched
    check find(r"(?<=ab)c", "abc", defaultRegexOptions()).matched
    check not find(r"(?<=ab)c", "axc", defaultRegexOptions()).matched

  test "negative lookbehind":
    check not find(r"(?<!a)b", "ab", defaultRegexOptions()).matched
    check find(r"(?<!a)b", "cb", defaultRegexOptions()).matched
    check find(r"(?<!a)b", "b", defaultRegexOptions()).matched

  test "captures inside lookbehind persist":
    let m = find(r"(?<=((a)(a)))b", "aab", defaultRegexOptions())
    check m.matched
    check m.groupStr("aab", 1) == "aa"
    check m.groupStr("aab", 2) == "a"

  test "fixed-width alternation and exact quantifiers":
    check find(r"(?<=a|b)c", "bc", defaultRegexOptions()).matched
    check find(r"(?<=a{2})b", "aab", defaultRegexOptions()).matched
    check not find(r"(?<=a{2})b", "ab", defaultRegexOptions()).matched

  test "assertions compose inside lookbehind":
    check find(r"(?<=(?=a)ab)c", "abc", defaultRegexOptions()).matched
    check find(r"(?<=\ba)b", "ab", defaultRegexOptions()).matched

  test "variable-width lookbehind is an error":
    expect(OpenParserRegexError): discard compile(r"(?<=a+)b")
    expect(OpenParserRegexError): discard compile(r"(?<=a|bc)b")
    expect(OpenParserRegexError): discard compile(r"(?<=a+b)c")

suite "Atomic groups and possessive quantifiers":
  test "atomic group commits to its first match":
    check not match(r"(?>a+)a", "aaa").matched
    check match(r"(?>a+)b", "aaab").matched
    check not find(r"(?>a|ab)c", "abc", defaultRegexOptions()).matched
    check find(r"(?>ab|a)c", "abc", defaultRegexOptions()).matched
    check not match(r"(?>(?>a+)a)", "aaa").matched

  test "possessive quantifiers do not backtrack":
    check not match(r"a++a", "aaa").matched
    check not match(r"a++a", "aa").matched
    check match(r"a+a", "aaa").matched
    check not match(r"a?+a", "a").matched
    check match(r"a?+a", "aa").matched
    check not match(r"a{2,3}+a", "aaa").matched
    check match(r"a{2,3}+a", "aaaa").matched
    check match(r"a*+b", "aaab").matched

  test "captures inside atomic groups survive":
    let m = find(r"(?>(a+))$", "aaa", defaultRegexOptions())
    check m.matched
    check m.groupStr("aaa", 1) == "aaa"

  test "atomic inside lookahead and findAll":
    check find(r"(?=(?>a+))a", "aaa", defaultRegexOptions()).matched
    let all = findAll(r"\w++", "ab cd")
    check all.len == 2
    check all[0].start == 0 and all[1].start == 3

  test "atomic prevents catastrophic backtracking":
    check not match(r"(?>a+)+$", "a".repeat(30) & "b").matched
    check match(r"(?>a+)+$", "a".repeat(30)).matched

  test "non-atomic parts still backtrack around atomics":
    check match(r"(?>a+)b", "aaab").matched
    check match(r"a(?>b+)c", "abbc").matched
    check match(r"a(?>b+)c", "abc").matched
    check match(r"(a+)(?>b+)", "aabb").matched

suite "Backreferences – \\1 and (?P=name)":
  test "numeric backreferences":
    check match(r"(a+)\1", "aaaa").matched
    check match(r"(\w+) \1", "hello hello").matched
    check not match(r"(\w+) \1", "hello world").matched
    check match(r"(a)(b)\2\1", "abba").matched
    check match(r"(ab)\1+", "ababab").matched
    let m = find(r"(\d+)-\1", "x 12-12 y", defaultRegexOptions())
    check m.matched and m.start == 2 and m.stop == 7
    check m.groupStr("x 12-12 y", 1) == "12"

  test "backreference to unmatched group fails":
    check not match(r"(a)?\1b", "b").matched
    check match(r"(a)?\1b", "aab").matched

  test "named backreferences":
    check match(r"(?P<x>a+)-(?P=x)", "aaa-aaa").matched
    check not match(r"(?P<x>a+)-(?P=x)", "aaa-aab").matched

  test "backreferences and lookahead":
    check match(r"(a)(?=\1)a", "aa").matched
    let m = find(r"(?=(\w+)\1)", "abab", defaultRegexOptions())
    check m.matched and m.start == 0 and m.stop == 0
    check m.groupStr("abab", 1) == "ab"

  test "backreferences with atomic groups":
    check not match(r"(?>(a+))\1", "aaaa").matched
    check match(r"(?>(a+))$", "aaaa").matched

  test "invalid backreferences are errors":
    expect(OpenParserRegexError): discard compile(r"\1")
    expect(OpenParserRegexError): discard compile(r"(\w)\2")
    expect(OpenParserRegexError): discard compile(r"(?P=x)")
    # [\1] is an octal escape inside a class, not a backreference;
    # see the octal-escapes suite.

  test "backreference patterns with replace":
    check replaceAll(r"(\w+)@\1", "a@a b@b", "X") == "X X"

suite "Prefilter regressions":
  test "\\s finds every whitespace byte, not just space/tab":
    check find(r"\s", "a\nb", defaultRegexOptions()).matched
    check find(r"\s", "\n", defaultRegexOptions()).matched
    check find(r"\s", "a\rb", defaultRegexOptions()).matched
    check find(r"\s", "a\fb", defaultRegexOptions()).matched
    check find(r"\s", "a\vb", defaultRegexOptions()).matched
    check findAll(r"\s", "a\nb c").len == 2

suite "Character classes – ] as first character":
  test "leading ] is a literal":
    check match(r"[]]", "]").matched
    check not match(r"[]]", "a").matched
    check match(r"[]a]+", "]a]").matched
    check match(r"[^]]", "a").matched
    check not match(r"[^]]", "]").matched
    check match(r"[]-a]", "^").matched

  test "lone [] is unterminated":
    expect(OpenParserRegexError): discard compile(r"[]")

suite "Character classes – octal escapes":
  test "octal escapes inside classes":
    check match(r"[\101]", "A").matched
    check match(r"[\12]", "\n").matched
    check match(r"[\1]", "\x01").matched
    check match(r"[\0]", "\0").matched
    check match(r"[\101-\103]", "B").matched
    check not match(r"[\101]", "B").matched

  test "octal stops at non-octal digits":
    check match(r"[\18]", "\x01").matched
    check match(r"[\18]", "8").matched

  test "bad octal escapes in class are errors":
    expect(OpenParserRegexError): discard compile(r"[\8]")
    expect(OpenParserRegexError): discard compile(r"[\9]")

  test "digit escapes outside classes are still backreferences":
    check match(r"(a)\1", "aa").matched
    expect(OpenParserRegexError): discard compile(r"\8")

suite "Character classes – && intersection":
  test "intersection of ranges and nested classes":
    check match(r"[a-z&&[^e]]", "f").matched
    check match(r"[a-z&&[^e]]", "d").matched
    check not match(r"[a-z&&[^e]]", "e").matched
    check not match(r"[a-z&&[^e]]", "1").matched
    check match(r"[[a-z]&&[^e]]", "f").matched

  test "intersection with a single-char segment":
    check match(r"[a-z&&b]", "b").matched
    check not match(r"[a-z&&b]", "a").matched

  test "chained intersections with escapes":
    check match(r"[\w&&[^\d]]", "a").matched
    check match(r"[\w&&[^\d]]", "_").matched
    check not match(r"[\w&&[^\d]]", "5").matched

  test "single & remains literal":
    check match(r"[a&b]", "&").matched
    check match(r"[&&a]", "&").matched
    check match(r"[&&a]", "a").matched

  test "outer negation applies after intersection":
    check match(r"[^a-z&&[^e]]", "e").matched
    check not match(r"[^a-z&&[^e]]", "b").matched

suite "Prefilter regressions – inner literal windows":
  test "mixed word/space gaps do not narrow the window unsoundly":
    let m1 = find(r"\w[\w\s]*\(", "a b(", defaultRegexOptions())
    check m1.matched and m1.start == 0 and m1.stop == 4
    let m2 = find(r"[\w\s]+\w\(", "a b(", defaultRegexOptions())
    check m2.matched and m2.start == 0 and m2.stop == 4

  test "single-run prefixes narrow to the last word run":
    let m = find(r"[a-zA-Z_]\w*\s*\(", "int foo (x", defaultRegexOptions())
    check m.matched and m.start == 4 and m.stop == 9

  test "nullable prefixes still try the anchor position":
    let m = find(r"x*\(", "ab(", defaultRegexOptions())
    check m.matched and m.start == 2 and m.stop == 3
    check find(r"\w*\s*\(", "a  (", defaultRegexOptions()).start == 0

suite "Shape fast paths enforce exact quantifier minimums":
  # execShape only implements minimums of 0, 1, or 2 (upper-class body);
  # {n,} variants with larger minimums must not take those fast paths.
  test "word and digit {n,} minimums":
    check findAll(r"\w{4,}", "abcdefgh ij", defaultRegexOptions()).len == 1
    check findAll(r"\d{3,}", "12 345 6", defaultRegexOptions()).len == 1
    check findAll(r"\w+", "abcdefgh ij", defaultRegexOptions()).len == 2

  test "digit-plus-suffix shapes require the exact {1} stems":
    check findAll(r"\d[uUlL]+", "5x 5u 123u", defaultRegexOptions()).len == 2
    check findAll(r"\d{3,}[uUlL]*", "12u 123u 1234", defaultRegexOptions()).len == 2
    let m = find(r"\d+[uUlL]*", "42UL x", defaultRegexOptions())
    check m.matched and m.start == 0 and m.stop == 4

  test "hex and upper-class {n,} minimums":
    check findAll(r"0[xX][0-9a-fA-F]{3,}", "0x12 0x1234", defaultRegexOptions()).len == 1
    check findAll(r"[A-Z_][A-Z0-9_]{3,}", "AB ABC ABCD", defaultRegexOptions()).len == 1
    check findAll(r"[A-Z_][A-Z0-9_]{2,}", "AB ABC ABCD", defaultRegexOptions()).len == 2

  test "literal-prefix shapes require exact {1} segments":
    check not find(r"typedef\s+\w{3,}\s+\w+", "typedef ab cd", defaultRegexOptions()).matched
    check not find(r"#define\s+\w{3,}", "#define ab", defaultRegexOptions()).matched
    check find(r"typedef\s+\w+\s+\w+", "typedef ab cd", defaultRegexOptions()).matched

  test "word-space-star-word shape requires exact stems":
    check not find(r"\w{2,}\s*\*+\s*\w+", "a * b", defaultRegexOptions()).matched
    check find(r"\w+\s*\*+\s*\w+", "a * b", defaultRegexOptions()).matched

suite "Linear assertion fast path":
  # Bodies that are a plain run of single-byte tests evaluate inline
  # (no sub-VM); capture-bearing or quantified bodies keep the sub-VM.
  test "multi-byte lookahead":
    check find(r"a(?=bc)bc", "abc", defaultRegexOptions()).stop == 3
    check not find(r"a(?=bd)bc", "abc", defaultRegexOptions()).matched

  test "negative multi-byte lookahead passes on second-byte mismatch":
    check find(r"a(?!bc).", "abx", defaultRegexOptions()).stop == 2
    check not find(r"a(?!bc).", "abc", defaultRegexOptions()).matched

  test "class and escape lookaheads":
    check find(r"\d+(?=[a-z])", "12a", defaultRegexOptions()).stop == 2
    check find(r"x(?!\d)", "xa", defaultRegexOptions()).matched
    check not find(r"x(?!\d)", "x5", defaultRegexOptions()).matched

  test "multi-byte lookbehind":
    let m = find(r"(?<=ab)c", "abc", defaultRegexOptions())
    check m.matched and m.start == 2 and m.stop == 3
    check not find(r"(?<!ab)c", "abc", defaultRegexOptions()).matched
    check find(r"(?<!ab)c", "axc", defaultRegexOptions()).matched

  test "assertions at end of input":
    check not find(r"\w+(?=\()", "abc", defaultRegexOptions()).matched
    check find(r"\w+(?=\()", "abc(", defaultRegexOptions()).stop == 3
    check find(r"x(?=.)", "x", defaultRegexOptions()).matched == false

  test "dot in assertion respects newline and dotAll":
    check not find(r"(?=.)\n", "\n", defaultRegexOptions()).matched
    check find(r"(?=(?s).)\n", "\n", defaultRegexOptions()).matched

  test "quantified and capturing bodies still use the sub-VM":
    check find(r"(?=\d+)\d+", "123a", defaultRegexOptions()).stop == 3
    let m = find(r"(?=(\w+))\w+", "abc", defaultRegexOptions())
    check m.matched and m.stop == 3
