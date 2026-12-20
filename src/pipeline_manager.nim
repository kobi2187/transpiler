## Pipeline Manager
##
## Orchestrates the entire transpilation pipeline from XLang JSON to output code.
## This is a higher-level manager than FixedPointTransformer - it coordinates
## all the steps: parsing, semantic analysis, transformations, and code generation.

import sequtils, strutils, os
import std/tables
import core/xlangtypes
import core/xlang_printer
import transforms/fixed_point_transformer
import transforms/transform_registry
import transforms/types
import error_collector
import semantic/semantic_analysis
import main_steps
import backends/nim/nim_backend
import backends/nim/nim_constants
import backends/tuck/tuck_backend
import backends/tuck/tuck_project
import transforms/tuck_passes

type
  PipelineConfig* = object
    ## Configuration for the transpilation pipeline
    inputFile*: string
    outputDir*: string
    inputRoot*: string
    verbose*: bool
    skipTransforms*: bool
    outputJson*: bool
    useStdout*: bool
    sameDir*: bool
    xlangOutput*: bool
    targetLang*: string   ## "nim" (default) or "tuck"

  PipelineResult* = object
    ## Result of running the pipeline
    success*: bool
    generatedCode*: string
    xlangAst*: XLangNode
    errors*: seq[string]

  TranspilationPipeline* = ref object
    ## Main pipeline orchestrator
    config*: PipelineConfig
    errorCollector*: ErrorCollector
    transformManager*: FixedPointTransformer
    backend*: NimBackend
    infiniteLoopFiles*: seq[tuple[file: string, iterations: int, kinds: seq[XLangNodeKind]]]

proc newTranspilationPipeline*(config: PipelineConfig): TranspilationPipeline =
  ## Create a new transpilation pipeline
  result = TranspilationPipeline(
    config: config,
    errorCollector: newErrorCollector(),
    backend: newNimBackend(),
    infiniteLoopFiles: @[]
  )

  # Create and register transform passes if not skipping
  if not config.skipTransforms:
    result.transformManager = newFixedPointTransformer()
    result.transformManager.errorCollector = result.errorCollector

    # The target picks its lowering passes
    let transformIDs = if config.targetLang == "tuck": tuckDefaultPassIDs
                       else: nimDefaultPassIDs

    # Load transforms from global registry
    var transforms: seq[TransformPass] = @[]
    for id in transformIDs:
      if globalTransformRegistry.hasKey(id):
        transforms.add(globalTransformRegistry[id])

    result.transformManager.addTransforms(transforms)

    if config.verbose:
      echo "DEBUG: Registered ", transforms.len, " transform passes for ",
           (if config.targetLang.len > 0: config.targetLang else: "nim")

proc lowerTuck(pipeline: TranspilationPipeline, inputFile: string,
               errors: var seq[string]): XLangNode =
  ## One file parsed, analysed and lowered with the Tuck passes; nil on a
  ## failure, which is added to `errors`. The Nim-only steps (enum renaming,
  ## Nim identifier sanitization, generic syntax, primitive type mapping) do
  ## not run: the Tuck backend shapes names and types itself.
  let verbose = pipeline.config.verbose
  var xlangAst: XLangNode
  try:
    xlangAst = stepParseXLang(inputFile, pipeline.errorCollector, verbose)
  except Exception as e:
    errors.add("Failed to parse input file: " & e.msg)
    return nil
  var semanticInfo: SemanticInfo
  try:
    semanticInfo = analyzeProgram(xlangAst, @TuckKeywords & @TuckHostKeywords)
  except Exception as e:
    errors.add("Semantic analysis failed: " & e.msg)
    return nil
  if not pipeline.config.skipTransforms:
    try:
      stepTransformPasses(xlangAst, semanticInfo, pipeline.transformManager,
                          inputFile, "tuck", pipeline.infiniteLoopFiles, verbose,
                          pipeline.config.xlangOutput)
    except Exception as e:
      errors.add("Transformation pipeline failed: " & e.msg)
      return nil
  if pipeline.config.xlangOutput:
    # the lowered tree, for debugging; opt-in so it never overwrites a
    # source `.xlang` of the same name
    let xlangTextPath = inputFile.changeFileExt("lowered.xlang")
    writeFile(xlangTextPath, printXlang(xlangAst))
    echo "✓ Generated lowered XLang text: ", xlangTextPath
  xlangAst

proc runTuck(pipeline: TranspilationPipeline): PipelineResult =
  ## The pipeline for the Tuck target, one file: lower it, emit it.
  result = PipelineResult(success: false, errors: @[])
  let inputFile = pipeline.config.inputFile
  echo "=== Processing: ", inputFile, " ==="
  let xlangAst = pipeline.lowerTuck(inputFile, result.errors)
  if xlangAst.isNil: return
  try:
    let code = generateTuck(xlangAst, inputFile)
    let path = tuckOutputPath(xlangAst, inputFile, pipeline.config.outputDir,
                              pipeline.config.inputRoot, pipeline.config.sameDir)
    writeTuck(code, path, pipeline.config.useStdout, pipeline.config.verbose)
    if not pipeline.config.useStdout: echo "✓ Generated Tuck: ", path
    result.generatedCode = code
  except Exception as e:
    result.errors.add("Code generation failed: " & e.msg)
    return
  result.success = true
  result.xlangAst = xlangAst

proc runTuckProject*(pipeline: TranspilationPipeline, files: seq[string]): seq[string] =
  ## Project mode (`--project`): every file lowered, then the whole set
  ## translated as Tuck modules that import each other (tuck_project.nim),
  ## each written to the output directory. Returns the errors.
  var lowered: seq[string]
  var asts: seq[XLangNode]
  for f in files:
    echo "=== Lowering: ", f, " ==="
    var errs: seq[string]
    let ast = pipeline.lowerTuck(f, errs)
    if ast.isNil:
      for e in errs: result.add f & ": " & e
    else:
      lowered.add f
      asts.add ast
  var notes: seq[string]
  var modules: seq[ProjectModule]
  try:
    modules = translateProject(lowered, asts, pipeline.config.inputRoot, notes,
      proc (i, n: int, module: string, units: int) =
        echo "=== Module ", i + 1, "/", n, ": ", module,
             (if units > 1: " (" & $units & " files, an import cycle)" else: ""), " ===")
  except Exception as e:
    result.add "project translation failed: " & e.msg
    when compileOption("stacktrace"):
      if existsEnv("XL_TRACE"): stderr.writeLine e.getStackTrace()
    return
  for n in notes: echo "note: ", n
  for m in modules:
    let path = pipeline.config.outputDir / (m.name & ".tuck")
    writeTuck(m.code, path, pipeline.config.useStdout, pipeline.config.verbose)
    if not pipeline.config.useStdout: echo "✓ Generated Tuck module: ", path

proc run*(pipeline: TranspilationPipeline): PipelineResult =
  ## Run the complete transpilation pipeline for a single file
  if pipeline.config.targetLang == "tuck":
    return pipeline.runTuck()
  result = PipelineResult(success: false, errors: @[])
  let inputFile = pipeline.config.inputFile
  let verbose = pipeline.config.verbose

  echo "=== Processing: ", inputFile, " ==="

  # Step 1: Parse JSON to XLang AST
  var xlangAst: XLangNode
  try:
    xlangAst = stepParseXLang(inputFile, pipeline.errorCollector, verbose)
  except Exception as e:
    result.errors.add("Failed to parse input file: " & e.msg)
    return

  # Step 1.5: Run semantic analysis using Nim keywords
  var semanticInfo: SemanticInfo
  try:
    if verbose:
      echo "DEBUG: Running semantic analysis with ", NimKeywords.len, " backend keywords..."
    semanticInfo = analyzeProgram(xlangAst, NimKeywords)
    if verbose:
      echo "✓ Semantic analysis complete"
      echo "  - Symbols: ", semanticInfo.allSymbols.len
      echo "  - Scopes: ", semanticInfo.allScopes.len
      echo "  - Renames: ", semanticInfo.renames.len
      if semanticInfo.warnings.len > 0:
        echo "  - Warnings: ", semanticInfo.warnings.len
  except Exception as e:
    result.errors.add("Semantic analysis failed: " & e.msg)
    return

  # Step 1.7: Normalize enum member access
  try:
    stepEnumNormalization(xlangAst, verbose, semanticInfo, pipeline.errorCollector)
  except Exception as e:
    result.errors.add("Enum normalization failed: " & e.msg)
    return

  # Step 2: Apply transformation passes
  if not pipeline.config.skipTransforms:
    try:
      stepTransformPasses(xlangAst, semanticInfo, pipeline.transformManager,
                         inputFile, "nim", pipeline.infiniteLoopFiles, verbose, pipeline.config.xlangOutput)
    except Exception as e:
      result.errors.add("Transformation pipeline failed: " & e.msg)
      return

  # Step 2.5: Apply Nim identifier sanitization
  try:
    if verbose:
      echo "DEBUG: Applying backend-specific identifier sanitization..."
    xlangAst = sanitizeIdentifiers(pipeline.backend, xlangAst)
    if verbose:
      echo "✓ Identifier sanitization applied"
  except Exception as e:
    result.errors.add("Identifier sanitization failed: " & e.msg)
    return

  # Step 2.6: Fix generic type syntax
  try:
    stepFixGenericTypes(xlangAst, verbose)
  except Exception as e:
    result.errors.add("Generic type fix failed: " & e.msg)
    return

  # Step 2.7: Apply primitive type mapping
  try:
    stepMapPrimitiveTypes(xlangAst, verbose)
  except Exception as e:
    result.errors.add("Primitive type mapping failed: " & e.msg)
    return

  # Step 2.8: Generate XLang text file for debugging
  # Only output xlang text file if both verbose and xlangOutput are enabled
  # if verbose and pipeline.config.xlangOutput:
  try:
    let xlangTextPath = inputFile.changeFileExt("xlang")
    let xlangText = printXlang(xlangAst)
    writeFile(xlangTextPath, xlangText)
    echo "✓ Generated XLang text: ", xlangTextPath
  except Exception as e:
    # Non-fatal - just warn and continue
    echo "WARNING: Failed to write .xlang file: ", e.msg

  # Step 3: Convert XLang AST to Nim AST and generate code
  var code: string
  try:
    let nimAst = convertFromXLang(pipeline.backend, xlangAst, semanticInfo, inputFile, verbose)
    code = generateCode(pipeline.backend, nimAst, verbose)

    # Step 4: Write outputs
    writeOutput(pipeline.backend, code, nimAst, xlangAst,
                inputFile, pipeline.config.outputDir, pipeline.config.inputRoot,
                pipeline.config.useStdout, pipeline.config.outputJson,
                pipeline.config.sameDir, verbose)
  except Exception as e:
    result.errors.add("Code generation failed: " & e.msg)
    return

  # Success!
  result.success = true
  result.generatedCode = code
  result.xlangAst = xlangAst

proc reportResults*(pipeline: TranspilationPipeline) =
  ## Report pipeline results (warnings, errors, infinite loops)

  # Report infinite loop files
  if pipeline.infiniteLoopFiles.len > 0:
    echo ""
    echo "=== INFINITE LOOP REPORT ==="
    echo "Files that reached max iterations (", pipeline.transformManager.maxIterations, "):"
    for entry in pipeline.infiniteLoopFiles:
      echo "  - ", entry.file
      echo "    Iterations: ", entry.iterations
      if entry.kinds.len > 0:
        echo "    Stuck on kinds: ", entry.kinds.mapIt($it).join(", ")
    echo ""
    echo "Total files with infinite loops: ", pipeline.infiniteLoopFiles.len
    echo ""

  # Report errors and warnings
  if pipeline.errorCollector.hasWarnings() or pipeline.errorCollector.hasErrors():
    pipeline.errorCollector.reportSummary()

  if not pipeline.errorCollector.hasErrors():
    echo "No errors encountered."

  if pipeline.infiniteLoopFiles.len == 0:
    echo "No infinite loops detected in transform passes"
