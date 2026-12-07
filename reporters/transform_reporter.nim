## Transform Reporter
##
## Validates that all transformation passes correctly eliminate external kinds.
## Runs on a directory of .xljs files and reports any remaining external kinds.
##
## Usage: ./transform_reporter <directory>

import std/[os, strutils, sequtils, tables, sets, json, options]
import core/xlangtypes
import core/xlang_children
import core/xlang_printer
import transforms/fixed_point_transformer
import transforms/transform_registry
import transforms/types
import transforms/nim_passes
import transforms/tuck_passes
import semantic/semantic_analysis
import backends/nim/nim_constants
import backends/tuck/tuck_backend
import error_collector
import main_steps

var targetLang = "nim"   ## whose lowering passes run: `--target-lang:tuck`

type
  TransformIssue = object
    filename: string
    externalKinds: seq[XLangNodeKind]
    loadError: string   ## the file did not load or the passes threw
    lastAst: XLangNode

  ReportResults = object
    totalFiles: int
    successFiles: int
    failedFiles: int
    issues: seq[TransformIssue]

proc collectAllKinds(node: XLangNode): HashSet[XLangNodeKind] =
  ## Every node kind anywhere in the tree.
  var kinds = initHashSet[XLangNodeKind]()
  walkAll(node, proc (k: XLangNode) = kinds.incl k.kind)
  kinds

proc isExternalKind(kind: XLangNodeKind): bool =
  ## A source-specific kind the target's passes should have lowered; for
  ## Tuck, less the ones its emitter translates itself.
  ($kind).startsWith("xnkExternal_") and
    not (targetLang == "tuck" and kind in tuckEmitterKinds)

proc getExternalKinds(kinds: HashSet[XLangNodeKind]): seq[XLangNodeKind] =
  ## Extract external kinds from a set of kinds
  result = @[]
  for kind in kinds:
    if isExternalKind(kind):
      result.add(kind)

proc findNodesWithKinds(node: XLangNode, targetKinds: seq[XLangNodeKind], path: string = ""): seq[tuple[path: string, node: XLangNode]] =
  ## Every node of one of `targetKinds`, with the declarations around it.
  if node.isNil: return
  if node.kind in targetKinds: result.add((path, node))
  let here = case node.kind
    of xnkNamespace: path & "/namespace:" & node.namespaceName
    of xnkClassDecl, xnkStructDecl, xnkInterfaceDecl: path & "/type:" & node.typeNameDecl
    of xnkFuncDecl: path & "/func:" & node.funcName
    of xnkMethodDecl: path & "/method:" & node.methodName
    else: path
  for c in children(node):
    result.add findNodesWithKinds(c, targetKinds, here)

proc nodeToJsonString(node: XLangNode, maxLength: int = 500): string =
  ## Convert node to JSON string representation (truncated)
  result = "<JSON output disabled for performance>"
  # TODO: Add actual JSON conversion when needed
  # try:
  #   let jsonNode = ... convert to json ...
  #   result = $jsonNode
  #   if result.len > maxLength:
  #     result = result[0 ..< maxLength] & "... (truncated)"
  # except:
  #   result = "<error converting to JSON>"

proc formatNodeDetails(node: XLangNode): string =
  ## The node's kind, then its XLang text (the first lines of it).
  result = "    Kind: " & $node.kind & "\n"
  let text = printXlang(node).splitLines
  for l in text[0 ..< min(text.len, 8)]:
    result &= "      " & l & "\n"
  if text.len > 8: result &= "      ...\n"

proc processXljsFile(filepath: string): TransformIssue =
  ## Process a single .xljs file and check for remaining external kinds
  result.filename = filepath

  try:
    # Load, analyse and lower it exactly as the transpiler does for the target
    let errs = newErrorCollector()
    var ast = stepParseXLang(filepath, errs, false)
    let keywords = if targetLang == "tuck": @TuckKeywords & @TuckHostKeywords
                   else: NimKeywords
    let semInfo = analyzeProgram(ast, keywords)
    var pm = newFixedPointTransformer()
    pm.errorCollector = errs
    for id in (if targetLang == "tuck": tuckDefaultPassIDs else: nimDefaultPassIDs):
      if globalTransformRegistry.hasKey(id): pm.addTransforms(@[globalTransformRegistry[id]])
    var loops: seq[tuple[file: string, iterations: int, kinds: seq[XLangNodeKind]]]
    stepTransformPasses(ast, semInfo, pm, filepath, targetLang, loops, false, false)

    # Check for loop warnings
    if pm.result.loopWarning:
      echo "\nWARNING: Potential infinite loop detected in ", filepath.extractFilename()
      echo "  After ", pm.result.iterations, " iterations, still processing kinds:"
      for kind in pm.result.loopKinds:
        echo "    - ", kind

    # Check if max iterations reached
    if pm.result.maxIterationsReached:
      echo "\nERROR: Max iterations reached in ", filepath.extractFilename()
      echo "  Transform pipeline did not converge after ", pm.result.iterations, " iterations"

    # Collect all kinds in the transformed AST
    let allKinds = collectAllKinds(ast)

    # Check for remaining external kinds
    result.externalKinds = getExternalKinds(allKinds)
    result.lastAst = ast

  except Exception as e:
    result.loadError = e.msg.splitLines()[0]
    result.externalKinds = @[]

proc findXljsFiles(directory: string): seq[string] =
  ## Recursively find all .xljs files in a directory
  result = @[]
  for kind, path in walkDir(directory):
    if kind == pcFile and path.endsWith(".xljs"):
      result.add(path)
    elif kind == pcDir:
      result.add(findXljsFiles(path))

proc generateReport(results: ReportResults): string =
  ## Generate a human-readable report
  result = "=" .repeat(80) & "\n"
  result &= "TRANSFORM VALIDATION REPORT\n"
  result &= "=" .repeat(80) & "\n\n"

  result &= "Summary:\n"
  result &= "  Total files: " & $results.totalFiles & "\n"
  result &= "  Successful: " & $results.successFiles & "\n"
  result &= "  Failed: " & $results.failedFiles & "\n"
  result &= "\n"

  if results.failedFiles == 0:
    result &= "✓ All files passed! No external kinds remaining.\n"
  else:
    result &= "✗ Issues found in " & $results.failedFiles & " files:\n\n"

    # Group by external kind
    var kindToFiles = initTable[XLangNodeKind, seq[string]]()
    for issue in results.issues:
      for kind in issue.externalKinds:
        if not kindToFiles.hasKey(kind):
          kindToFiles[kind] = @[]
        kindToFiles[kind].add(issue.filename)

    for issue in results.issues:
      if issue.loadError.len > 0:
        result &= "  not processed: " & issue.filename & "\n    " & issue.loadError & "\n"
    result &= "\nIssues by external kind:\n"
    for kind, files in kindToFiles:
      result &= "\n  " & $kind & " (" & $files.len & " files):\n"
      for file in files:
        result &= "    - " & file & "\n"

    result &= "\n" & "-".repeat(80) & "\n"
    result &= "Detailed Issues:\n"
    result &= "-".repeat(80) & "\n\n"

    for i, issue in results.issues:
      if issue.externalKinds.len > 0:
        result &= "[" & $(i+1) & "] " & issue.filename & "\n"
        result &= "  External kinds remaining: " & issue.externalKinds.join(", ") & "\n\n"

        # Find and display each problematic node with context
        let problematicNodes = findNodesWithKinds(issue.lastAst, issue.externalKinds)
        result &= "  Found " & $problematicNodes.len & " node(s) with external kinds:\n\n"

        for j, (path, node) in problematicNodes:
          result &= "  [" & $(j+1) & "] Location: " & path & "\n"
          result &= formatNodeDetails(node)
          result &= "\n"

        result &= "\n"

proc main() =
  if paramCount() < 1:
    echo "Usage: transform_reporter [--target-lang:nim|tuck] <directory>"
    echo ""
    echo "Validates that transformation passes eliminate all external kinds."
    quit(1)

  var directory = ""
  for i in 1 .. paramCount():
    let a = paramStr(i)
    if a.startsWith("--target-lang:"): targetLang = a.split(':', 1)[1]
    else: directory = a

  if not dirExists(directory):
    echo "Error: Directory not found: ", directory
    quit(1)

  echo "Scanning for .xljs files in: ", directory
  let xljsFiles = findXljsFiles(directory)
  echo "Found ", xljsFiles.len, " .xljs files"
  echo ""

  if xljsFiles.len == 0:
    echo "No .xljs files found."
    quit(0)

  var results = ReportResults(
    totalFiles: xljsFiles.len,
    successFiles: 0,
    failedFiles: 0,
    issues: @[]
  )

  # Process each file
  for i, filepath in xljsFiles:
    stdout.write("\rProcessing [" & $(i+1) & "/" & $xljsFiles.len & "] " & filepath.extractFilename())
    stdout.flushFile()

    let issue = processXljsFile(filepath)

    if issue.externalKinds.len > 0 or issue.loadError.len > 0:
      results.failedFiles.inc()
      results.issues.add(issue)
    else:
      results.successFiles.inc()

  echo "\n"

  # Generate and display report
  let report = generateReport(results)
  echo report

  # Write report to file
  let reportPath = "transform_validation_report.txt"
  writeFile(reportPath, report)
  echo "Report written to: ", reportPath

when isMainModule:
  main()
