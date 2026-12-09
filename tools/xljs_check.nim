## xljs_check FILE.xljs... — report every place a parser's output departs from
## the XLang schema (src/core/xlang_schema.nim). Exit 1 if any does.
##
##   --strict   also report required node fields that are missing or null
import std/[json, os, strutils]
import ../src/core/xlang_schema

proc main() =
  var strict = false
  var files: seq[string]
  for a in commandLineParams():
    if a == "--strict": strict = true
    else: files.add a
  if files.len == 0:
    quit "usage: xljs_check [--strict] FILE.xljs..."
  var bad = 0
  for f in files:
    var text = readFile(f)
    if text.startsWith("\xEF\xBB\xBF"): text = text[3 .. ^1]
    var j: JsonNode
    try:
      j = parseJson(text)
    except JsonParsingError as e:
      inc bad
      echo f, ": not JSON: ", e.msg
      continue
    var problems = checkSchema(j)
    if strict: problems.add requiredNodesMissing(j)
    if problems.len == 0:
      echo f, ": ok"
    else:
      inc bad
      echo f, ": ", problems.len, " problem(s)"
      for p in problems: echo "  ", p
  if bad > 0: quit 1

main()
