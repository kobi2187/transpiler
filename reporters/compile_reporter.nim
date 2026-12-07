## Compilation Report Tool
## Tests compilation of generated Nim files and produces a detailed error report.
## With `--lang tuck` it checks generated Tuck instead: `tuck ch` on every
## `.tuck` file; with `--build` also `tuck b`; with `--run` it runs each
## binary and compares its output with the `NAME.out` beside `NAME.tuck`
## (or in `--expect DIR`). Each file's `pending:` holes are counted too.

import std/[os, osproc, strutils, strformat, tables, sequtils, times, re, algorithm]

type
  CompileResult = object
    file: string
    success: bool
    errorCount: int
    errors: seq[string]
    compileTime: float
    holes: int   ## Tuck: the `pending` stubs the file declares

  ErrorCategory = enum
    ecTypeError
    ecUndeclaredIdentifier
    ecUndeclaredField
    ecUndeclaredRoutine
    ecSyntaxError
    ecImportError
    ecPragmaError
    ecExpressionNoType
    ecCannotAssign
    ecTuckParse          ## `tuck ch`: a parse error (TK-PA..)
    ecTuckType           ## `tuck ch`: a type or effect error
    ecTuckInternal       ## the Tuck compiler itself failed (an exception, an invariant)
    ecTuckBackend        ## `tuck b`: the code Tuck generated did not build
    ecRunMismatch        ## the binary ran, but its output differs from the expected
    ecOther

  ErrorStats = object
    category: ErrorCategory
    count: int
    examples: seq[tuple[file: string, msg: string]]

proc categorizeError(errMsg: string): ErrorCategory =
  ## Categorize an error message
  let lower = errMsg.toLowerAscii()
  # Tuck mode tags its messages
  if errMsg.startsWith("[tuck-parse]"): return ecTuckParse
  if errMsg.startsWith("[tuck-type]"): return ecTuckType
  if errMsg.startsWith("[tuck-internal]"): return ecTuckInternal
  if errMsg.startsWith("[tuck-backend]"): return ecTuckBackend
  if errMsg.startsWith("[run]"): return ecRunMismatch

  # Check for undeclared field errors (including the mysterious "undeclared field: '.'")
  if "undeclared field:" in lower:
    return ecUndeclaredField

  # Check for undeclared routine/procedure calls
  elif "undeclared routine" in lower or "attempting to call undeclared" in lower:
    return ecUndeclaredRoutine

  # Check for "expression has no type" errors
  elif "has no type" in lower or "expression '' has no type" in lower or "expression ''" in lower:
    return ecExpressionNoType

  # Check for assignment errors
  elif "cannot be assigned to" in lower or "'' cannot be assigned" in lower:
    return ecCannotAssign

  # Type errors
  elif "type mismatch" in lower or "got <" in lower:
    return ecTypeError

  # Expression expected errors (often from syntax issues)
  elif "expression expected" in lower:
    return ecSyntaxError

  # Undeclared identifiers
  elif "undeclared identifier" in lower or "not declared" in lower or "unknown identifier" in lower:
    return ecUndeclaredIdentifier

  # Syntax errors
  elif "invalid" in lower and ("syntax" in lower or "pragma" in lower or "indentation" in lower):
    return ecSyntaxError

  # Import/module errors
  elif "cannot open" in lower or ("module" in lower and "invalid" in lower):
    return ecImportError

  # Pragma errors
  elif "pragma" in lower:
    return ecPragmaError

  else:
    return ecOther

proc extractErrorMessage(line: string): string =
  ## Extract just the error message part
  # Format: filepath(line, col) Error: message
  let parts = line.split("Error:")
  if parts.len > 1:
    return parts[1].strip()
  let parts2 = line.split("Warning:")
  if parts2.len > 1:
    return parts2[1].strip()
  return line.strip()

var nimPath = "nim"     ## `--nim PATH`
var tuckPath = "tuck"   ## `--tuck PATH`

proc compileNimFile(filePath: string, verbose: bool = false): CompileResult =
  ## Try to compile a single Nim file and capture errors
  result.file = filePath
  result.success = false
  result.errors = @[]

  let startTime = cpuTime()

  # Use nim check for faster checking without full compilation
  let (output, exitCode) = execCmdEx(quoteShell(nimPath) & " check --hints:off --warnings:off " & quoteShell(filePath))

  result.compileTime = cpuTime() - startTime
  result.success = (exitCode == 0)

  if not result.success:
    # Parse errors from output
    for line in output.splitLines():
      if "Error:" in line:
        result.errors.add(extractErrorMessage(line))
        result.errorCount.inc
      elif verbose and "Warning:" in line:
        result.errors.add(extractErrorMessage(line))

  if verbose and result.success:
    echo "✓ ", filePath

proc tuckErrors(output: string): seq[string] =
  ## The errors in `tuck` output, each tagged with its category.
  let lines = output.splitLines()
  for i, line in lines:
    let t = line.strip()
    if t.startsWith("[Parse Error"):
      # `[Parse Error TK-PA13] at line L, column C:` then `  file: message`
      let code = t[1 ..< t.find(']')].replace("Parse Error ", "")
      var msg = if i + 1 < lines.len: lines[i + 1].strip() else: ""
      let colon = msg.find(".tuck: ")
      if colon >= 0: msg = msg[colon + 7 .. ^1]
      result.add "[tuck-parse] " & code & ": " & msg
    elif "Type Error:" in t or "Effect Error:" in t or "Check Error:" in t:
      result.add "[tuck-type] " & t[t.find(" Error:") + 1 .. ^1]
    elif "unhandled exception" in t or t.startsWith("Error: unhandled"):
      result.add "[tuck-internal] " & t.replace("Error: unhandled exception: ", "")
    elif " Error: " in t and ".nim(" in t:
      # the backend compiler's own error on the code Tuck generated
      result.add "[tuck-backend] " & t[t.find(" Error: ") + 8 .. ^1]
    elif t.startsWith("Error:") or t.startsWith("error:"):
      result.add "[tuck-type] " & t

proc compileTuckFile(filePath: string, build, run: bool, expectDirs: seq[string],
                     verbose: bool = false): CompileResult =
  ## `tuck ch` (then `tuck b`, then a run against the expected output).
  result.file = filePath
  let startTime = cpuTime()
  var inPending = false
  for line in readFile(filePath).splitLines():
    if line == "pending:": inPending = true
    elif inPending and line.startsWith("  fn "): inc result.holes
    elif inPending and line.len > 0 and not line.startsWith(" "): inPending = false
  proc fail(r: var CompileResult, errs: seq[string], fallback: string) =
    r.errors.add(if errs.len > 0: errs else: @[fallback])
    r.errorCount = r.errors.len
  let (chOut, chCode) = execCmdEx(quoteShell(tuckPath) & " ch " & quoteShell(filePath))
  let chErrs = tuckErrors(chOut)
  if chCode != 0 or chErrs.len > 0:
    result.fail(chErrs, "[tuck-type] tuck ch exited " & $chCode)
    result.compileTime = cpuTime() - startTime
    return
  if build or run:
    let name = filePath.splitFile.name
    let outDir = getTempDir() / "compile_reporter" / name & ".bin"
    createDir(outDir.parentDir)
    let (bOut, bCode) = execCmdEx(quoteShell(tuckPath) & " b " & quoteShell(filePath) &
                                  " -o:" & quoteShell(outDir))
    if bCode != 0:
      result.fail(tuckErrors(bOut), "[tuck-backend] tuck b exited " & $bCode)
      result.compileTime = cpuTime() - startTime
      return
    if run:
      var expected = filePath.parentDir / name & ".out"
      for d in expectDirs:
        if fileExists(d / name & ".out"): expected = d / name & ".out"
      if fileExists(expected):
        # stdout only (pending stubs report on stderr); an expected file
        # ending in `exit=N` (tests/tuck/run.sh's) checks the exit code too
        var (rOut, rCode) = execCmdEx(quoteShell(outDir / name), options = {poUsePath})
        let want = readFile(expected)
        let wl = want.strip.splitLines
        if wl.len > 0 and wl[^1].startsWith("exit="):
          if rOut.len > 0 and not rOut.endsWith("\n"): rOut.add "\n"
          rOut.add "exit=" & $rCode & "\n"
        if rOut.strip(leading = false) != want.strip(leading = false):
          let got = rOut.splitLines()
          let exp = want.splitLines()
          var at = 0
          while at < min(got.len, exp.len) and got[at] == exp[at]: inc at
          result.fail(@["[run] line " & $(at + 1) & ": expected `" &
                        (if at < exp.len: exp[at] else: "<end>") & "`, got `" &
                        (if at < got.len: got[at] else: "<end>") & "` (exit " & $rCode & ")"], "")
          result.compileTime = cpuTime() - startTime
          return
      elif verbose:
        echo "  (no expected output for ", name, ")"
  result.success = true
  result.compileTime = cpuTime() - startTime
  if verbose: echo "✓ ", filePath, (if result.holes > 0: " (" & $result.holes & " holes)" else: "")

proc generateReport(results: seq[CompileResult], outputPath: string = "", filterCategories: seq[ErrorCategory] = @[]) =
  ## Generate a detailed compilation report
  var errorsByCategory = initTable[ErrorCategory, seq[tuple[file: string, msg: string]]]()
  var totalFiles = results.len
  var successCount = 0
  var totalErrors = 0

  # Collect statistics (with optional filtering)
  var filteredErrors = 0
  for res in results:
    if res.success:
      successCount.inc
    else:
      for err in res.errors:
        let cat = categorizeError(err)
        # If filter is set, ONLY include filtered categories
        if filterCategories.len > 0:
          if cat notin filterCategories:
            filteredErrors.inc
            continue
        totalErrors.inc
        if not errorsByCategory.hasKey(cat):
          errorsByCategory[cat] = @[]
        errorsByCategory[cat].add((file: res.file, msg: err))

  # Build report
  var report = ""

  report.add "╔═══════════════════════════════════════════════════════╗\n"
  report.add "║         COMPILATION REPORT                            ║\n"
  report.add "╚═══════════════════════════════════════════════════════╝\n\n"

  report.add &"Total files tested:  {totalFiles}\n"
  report.add &"Successful:          {successCount} ({(successCount*100/totalFiles).formatFloat(ffDecimal, 2)}%)\n"
  report.add &"Failed:              {totalFiles - successCount} ({((totalFiles-successCount)*100/totalFiles).formatFloat(ffDecimal, 2)}%)\n"
  report.add &"Total errors:        {totalErrors}\n"
  if filteredErrors > 0:
    report.add &"Excluded errors:     {filteredErrors} (not matching filter)\n"
  report.add "\n"

  if successCount > 0:
    report.add "Successfully compiled files:\n"
    for res in results:
      if res.success:
        let holes = if res.holes > 0: &"  ({res.holes} pending holes)" else: ""
        report.add &"  ✓ {res.file}{holes}\n"
    report.add "\n"

  if errorsByCategory.len > 0:
    report.add "╔═══════════════════════════════════════════════════════╗\n"
    report.add "║         ERRORS BY CATEGORY                            ║\n"
    report.add "╚═══════════════════════════════════════════════════════╝\n\n"

    # Sort categories by count
    var catCounts: seq[tuple[cat: ErrorCategory, count: int]] = @[]
    for cat, errors in errorsByCategory:
      catCounts.add((cat: cat, count: errors.len))
    catCounts.sort(proc (a, b: auto): int = cmp(b.count, a.count))

    for item in catCounts:
      report.add &"  {$item.cat:<25}: {item.count} occurrences\n"

    report.add "\n"
    report.add "╔═══════════════════════════════════════════════════════╗\n"
    report.add "║         DETAILED ERROR BREAKDOWN                      ║\n"
    report.add "╚═══════════════════════════════════════════════════════╝\n\n"

    var errorNum = 1
    for item in catCounts:
      let errors = errorsByCategory[item.cat]
      report.add "════════════════════════════════════════════════════════════════════════════════\n"
      report.add &"ERROR CATEGORY {errorNum}: {$item.cat} ({errors.len} occurrences)\n"
      report.add "────────────────────────────────────────────────────────────────────────────────\n"

      # Group identical error messages
      var errorGroups = initTable[string, seq[string]]()
      for (file, msg) in errors:
        if not errorGroups.hasKey(msg):
          errorGroups[msg] = @[]
        errorGroups[msg].add(file)

      # Show top 5 most common error messages for this category
      var sortedErrors: seq[tuple[msg: string, files: seq[string]]] = @[]
      for msg, files in errorGroups:
        sortedErrors.add((msg: msg, files: files))
      sortedErrors.sort(proc (a, b: auto): int = cmp(b.files.len, a.files.len))

      for i, err in sortedErrors[0..min(4, sortedErrors.high)]:
        report.add &"\n  Error message: {err.msg}\n"
        report.add &"  Occurs in {err.files.len} file(s):\n"
        for j, file in err.files[0..min(2, err.files.high)]:
          report.add &"    - {file}\n"
        if err.files.len > 3:
          report.add &"    ... and {err.files.len - 3} more file(s)\n"

      if sortedErrors.len > 5:
        report.add &"\n  ... and {sortedErrors.len - 5} more unique error messages\n"

      report.add "\n"
      errorNum.inc

  # Output report
  if outputPath != "":
    writeFile(outputPath, report)
    echo "Report written to: ", outputPath
  echo report

proc main() =
  var dirPath = ""
  var outputPath = ""
  var verbose = false
  var maxFiles = 0  # 0 means all files
  var maxErrors = 0  # 0 means unlimited
  var filterCategories: seq[ErrorCategory] = @[]
  var lang = "nim"
  var build, run = false
  var expectDirs: seq[string]

  # Parse command line arguments
  var i = 1
  while i <= paramCount():
    let arg = paramStr(i)
    case arg
    of "-o", "--output":
      i.inc
      if i <= paramCount():
        outputPath = paramStr(i)
    of "-v", "--verbose":
      verbose = true
    of "--max":
      i.inc
      if i <= paramCount():
        maxFiles = parseInt(paramStr(i))
    of "--max-errors":
      i.inc
      if i <= paramCount():
        maxErrors = parseInt(paramStr(i))
    of "--lang":
      i.inc
      if i <= paramCount(): lang = paramStr(i)
    of "--nim":
      i.inc
      if i <= paramCount(): nimPath = paramStr(i)
    of "--tuck":
      i.inc
      if i <= paramCount(): tuckPath = paramStr(i)
    of "--build": build = true
    of "--run": run = true
    of "--expect":
      i.inc
      if i <= paramCount(): expectDirs.add paramStr(i)
    of "--filter":
      i.inc
      if i <= paramCount():
        let filterStr = paramStr(i).toLowerAscii()
        case filterStr
        of "parse": filterCategories.add(ecTuckParse)
        of "internal": filterCategories.add(ecTuckInternal)
        of "backend": filterCategories.add(ecTuckBackend)
        of "run": filterCategories.add(ecRunMismatch)
        of "import": filterCategories.add(ecImportError)
        of "syntax": filterCategories.add(ecSyntaxError)
        of "type":
          filterCategories.add(ecTypeError)
          filterCategories.add(ecTuckType)
        of "undeclared":
          filterCategories.add(ecUndeclaredIdentifier)
          filterCategories.add(ecUndeclaredField)
          filterCategories.add(ecUndeclaredRoutine)
        else:
          echo "Unknown filter: ", filterStr
    else:
      if dirPath == "":
        dirPath = arg
    i.inc

  if dirPath == "":
    echo "Usage: compile_reporter <directory> [-o output_file] [-v] [--max N] [--max-errors N] [--filter CATEGORY]"
    echo ""
    echo "Options:"
    echo "  -o, --output <file>     Write report to file"
    echo "  -v, --verbose           Show progress"
    echo "  --max N                 Limit to first N files"
    echo "  --max-errors N          Stop after collecting N errors (0 = unlimited)"
    echo "  --filter CATEGORY       Show ONLY errors of this category"
    echo "                          (import, syntax, type, undeclared; tuck: parse, internal, backend, run)"
    echo "  --lang nim|tuck         Which generated files to check (default: nim)"
    echo "  --nim PATH, --tuck PATH The compilers (default: from PATH)"
    echo "  --build                 Tuck: also build each file (`tuck b`)"
    echo "  --run                   Tuck: build, run, and compare with NAME.out"
    echo "  --expect DIR            Tuck: where NAME.out files are, besides beside NAME.tuck (repeatable)"
    quit(1)

  if not dirExists(dirPath):
    echo "Error: Directory not found: ", dirPath
    quit(1)

  let ext = if lang == "tuck": ".tuck" else: ".nim"
  echo "Scanning for ", ext, " files in: ", dirPath

  # Collect all generated files
  var nimFiles: seq[string] = @[]
  for file in walkDirRec(dirPath):
    if file.endsWith(ext):
      nimFiles.add(file)
  nimFiles.sort()

  if maxFiles > 0 and nimFiles.len > maxFiles:
    nimFiles = nimFiles[0..<maxFiles]

  echo "Found ", nimFiles.len, " ", ext, " files"
  echo "Starting compilation tests...\n"

  # Test compilation of each file
  var results: seq[CompileResult] = @[]
  var fileNum = 0
  var totalErrorsSoFar = 0
  for file in nimFiles:
    fileNum.inc
    if verbose or (fileNum mod 10 == 0):
      echo &"[{fileNum}/{nimFiles.len}] Testing: {file}"

    let result = if lang == "tuck": compileTuckFile(file, build, run, expectDirs, verbose)
                 else: compileNimFile(file, verbose)
    results.add(result)

    # Check if we've hit max errors limit
    if maxErrors > 0 and not result.success:
      totalErrorsSoFar += result.errorCount
      if totalErrorsSoFar >= maxErrors:
        echo &"\nReached error limit ({maxErrors}). Stopping after {fileNum} files."
        break

  echo "\n"
  echo "Compilation testing complete!"
  echo "Generating report...\n"

  generateReport(results, outputPath, filterCategories)

when isMainModule:
  main()
