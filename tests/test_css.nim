import std/[unittest, strutils, sequtils]
import openparser/css/[parser, ast, syntax, syntaxdata, validator]

let data = loadCssData()

proc componentToString(c: CssValue): string =
  case c.kind
  of cvkDimension: result = c.dimValue & c.dimUnit
  of cvkNumber: result = $c.numValue
  of cvkPercentage: result = $c.pctValue & "%"
  of cvkIdent: result = c.identValue
  of cvkString: result = "\"" & c.strValue & "\""
  of cvkPreserved: result = "PRESERVED:" & c.preservedValue
  of cvkFunction: result = c.funcName & "(...)"
  of cvkComment: result = "/*" & c.commentText & "*/"
  else: result = $c.kind

let rawCss = "a { background: transparent var(--bs-btn-close-bg) center / 1em auto no-repeat; }"
let style = parseCss(rawCss)
for node in style.nodes:
  if node.kind == cssRuleSet:
    for decl in node.declarations:
      if decl.kind == cssDeclaration:
        echo "Property: ", decl.property, " = ", decl.rawValue
        echo "  Components:"
        for i, c in decl.valueComponents:
          echo "    [", i, "] ", c.kind, " = ", componentToString(c)
        let result = validate(data, decl.property, decl.valueComponents)
        echo "  Valid: ", result.valid
        if not result.valid and result.errors.len > 0:
          echo "  Reason: ", result.errors[0].message

suite "CSS selectors":

  proc selParts(css: string): seq[string] =
    let style = parseCss(css)
    for node in style.nodes:
      if node.kind == cssRuleSet:
        for sel in node.selectors:
          result.add(sel.parts.join(""))

  test "class names keep underscores":
    # Regression: the class lexer stopped at '_', splitting
    # `.post-ref__body` into a class plus a type selector.
    check selParts(".post-ref__body { color: red; }") == @[".post-ref__body"]
    check selParts("._leading { color: red; }") == @["._leading"]
    check selParts(".a-b_c-d_e { color: red; }") == @[".a-b_c-d_e"]

  test "descendant combinator still recorded":
    check selParts(".parent .child_name { color: red; }") == @[".parent .child_name"]

  test "round-trips underscore classes in both modes":
    let style = parseCss(".post-ref__body { color: red; }")
    check toString(style.nodes[0], 0, CSSOpts(minify: true)) == ".post-ref__body{color:red;}"
    check ".post-ref__body {" in toString(style.nodes[0], 0, CSSOpts(minify: false))

  test "pseudo-class functions are not duplicated":
    check selParts(".a:not(.b_c) { color: red; }") == @[".a:not(.b_c)"]
    check selParts(".a:is(.post-ref__body) { color: red; }") == @[".a:is(.post-ref__body)"]
