## Project mode: a directory of lowered XLang files as Tuck modules that
## import each other, rather than each file alone (where a type or fn from
## another file can only be a stub).
##
## 1. Each file is a unit (a Go package, every file of one directory, is
##    one: a type's methods may be in another of its files). Its top-level
##    names are indexed, and every name it uses that another unit declares
##    is resolved to that unit: the one it imports, else one in its own
##    directory, else the only one.
## 2. Tuck refuses import cycles, so the units of each cycle (a strongly
##    connected component of the resolved references) become one module.
##    The modules then import each other acyclically.
## 3. Each module is built from its own declarations plus the TYPE
##    declarations it needs from the modules it imports (the type mapper
##    must know them), marked foreign. After the build, each foreign type is
##    made its home model's (names, members, statics), and each foreign fn
##    and constant is the home model's own object: the home module is built
##    first, so its names, effects and write-backs are settled. The emitter
##    writes only the module's own declarations, and imports the rest.

import std/[tables, sets, os, strutils, algorithm, options, sequtils]
import ../../core/xlangtypes
import ../../core/xlang_children
import tuck_names, tuck_model, tuck_emit, tuck_lib

type
  Unit = object
    files: seq[string]
    path: string                    ## module path: relative, `.`-separated
    decls: seq[XLangNode]           ## top-level declarations
    lang: string
    declared: Table[string, seq[XLangNode]]   ## name → its declarations
    imports: seq[string]

  ProjectModule* = object
    name*: string                   ## the Tuck module name
    files*: seq[string]             ## the inputs it was made from
    code*: string

# =============================================================================
# Indexing
# =============================================================================

proc topDecls(decls: seq[XLangNode]): seq[XLangNode] =
  ## Top-level declarations, namespaces and modules flattened.
  for d in decls:
    if d.isNil: continue
    case d.kind
    of xnkNamespace: result.add topDecls(d.namespaceBody)
    of xnkModule: result.add topDecls(d.moduleBody)
    else: result.add d

proc boundName(d: XLangNode): string =
  ## The name a top-level declaration binds, "" for none.
  case d.kind
  of xnkClassDecl, xnkStructDecl, xnkInterfaceDecl: d.typeNameDecl
  of xnkEnumDecl: d.enumName
  of xnkSumTypeDecl: d.sumName
  of xnkTypeAlias: d.aliasName
  of xnkFuncDecl: d.funcName
  of xnkMethodDecl: (if d.receiver.isNone: d.methodName else: "")
  of xnkVarDecl, xnkLetDecl, xnkConstDecl: d.declName
  else: ""

proc isTypeDecl(d: XLangNode): bool =
  d.kind in {xnkClassDecl, xnkStructDecl, xnkInterfaceDecl, xnkEnumDecl,
             xnkSumTypeDecl, xnkTypeAlias}

proc lastPart(s: string): string =
  let i = s.rfind('.')
  if i >= 0: s[i + 1 .. ^1] else: s

proc refsOf(n: XLangNode, into: var HashSet[string]) =
  ## Every name `n` may use: identifiers, type names (also by their last
  ## part), variant types. An over-approximation; only names another unit
  ## declares count.
  var found: HashSet[string]
  walkAll(n, proc (k: XLangNode) =
    case k.kind
    of xnkIdentifier: found.incl k.identName
    of xnkNamedType:
      found.incl k.typeName
      found.incl k.typeName.lastPart
    of xnkGenericType: found.incl k.genericTypeName.lastPart
    of xnkVariantPattern: found.incl k.patTypeName.lastPart
    else: discard)
  for x in found: into.incl x

proc shapeOf(d: XLangNode): XLangNode =
  ## What an importer needs of a type declaration: everything but its
  ## methods' and constructors' bodies (each left an empty block, so a
  ## method is not taken for an abstract one). After the build the type's
  ## members are its home model's anyway. The bodies are left out before the
  ## copy is made, not after: a large class is copied for every importer.
  if d.kind notin {xnkClassDecl, xnkStructDecl, xnkInterfaceDecl}:
    deepCopy(result, d)
    return
  var shallow: XLangNode
  new(shallow)
  shallow[] = d[]
  shallow.members = @[]
  for mem in d.members:
    var m: XLangNode
    new(m)
    m[] = mem[]
    case m.kind
    of xnkMethodDecl:
      if m.mbody != nil: m.mbody = XLangNode(kind: xnkBlockStmt)
    of xnkFuncDecl:
      if m.body != nil: m.body = XLangNode(kind: xnkBlockStmt)
    of xnkConstructorDecl:
      m.constructorBody = XLangNode(kind: xnkBlockStmt)
      m.constructorInitializers = @[]
    else: discard
    shallow.members.add m
  deepCopy(result, shallow)

var refsCache: Table[(pointer, bool), HashSet[string]]
  ## a declaration's names (whole, or its shape's): every module that imports
  ## its type asks again

proc declRefs(d: XLangNode, whole: bool, into: var HashSet[string]) =
  ## The names a type declaration uses: all of them (`whole`, a base class,
  ## whose code is copied), or its shape's (its bases, its fields' types and
  ## initializers, its methods' parameter and result types; not what its
  ## method bodies use: an importer needs the type, not its code).
  let key = (cast[pointer](d), whole)
  if key notin refsCache:
    var r: HashSet[string]
    if whole: refsOf(d, r) else: refsOf(shapeOf(d), r)
    refsCache[key] = r
  for x in refsCache[key]: into.incl x

proc unitPath(file, root: string): string =
  var rel = file.absolutePath.relativePath(root.absolutePath)
  rel = rel.changeFileExt("")
  rel.replace(DirSep, '.').replace('/', '.')

# =============================================================================
# The module graph
# =============================================================================

proc choose(u: Unit, cands: seq[int], units: seq[Unit]): int =
  ## Which unit's declaration a name `u` uses refers to, when several
  ## declare it: the one `u` imports, else one in `u`'s directory, else the
  ## first.
  if cands.len == 1: return cands[0]
  for c in cands:
    for imp in u.imports:
      if imp == units[c].path or imp.endsWith("." & units[c].path) or
         units[c].path.endsWith("." & imp) or units[c].path == imp.replace("/", "."):
        return c
  let dir = u.path.rsplit('.', 1)[0]
  for c in cands:
    if units[c].path.rsplit('.', 1)[0] == dir: return c
  cands[0]

proc tarjan(n: int, edges: seq[HashSet[int]]): seq[seq[int]] =
  ## Strongly connected components, each after every component it reaches
  ## (dependencies first).
  var index = newSeq[int](n)
  var low = newSeq[int](n)
  var onStack = newSeq[bool](n)
  for i in 0 ..< n: index[i] = -1
  var stack: seq[int]
  var counter = 0
  var comps: seq[seq[int]]
  proc strong(v: int) =
    index[v] = counter
    low[v] = counter
    inc counter
    stack.add v
    onStack[v] = true
    for w in edges[v].items.toSeq.sorted:
      if index[w] < 0:
        strong(w)
        low[v] = min(low[v], low[w])
      elif onStack[w]:
        low[v] = min(low[v], index[w])
    if low[v] == index[v]:
      var comp: seq[int]
      while true:
        let w = stack.pop()
        onStack[w] = false
        comp.add w
        if w == v: break
      comps.add comp.sorted
  for v in 0 ..< n:
    if index[v] < 0: strong(v)
  comps

proc moduleName(path: string, taken: var HashSet[string]): string =
  ## A Tuck module name for module path `path` (`h2d.col.Point` →
  ## `h2dColPoint`), apart from Tuck's std, the compat modules and the
  ## project's other modules.
  var parts: seq[string]
  for p in path.split('.'):
    if p.len > 0: parts.add p
  var base = valueName(parts.join("_"))
  if base in TuckStdModules or base in CompatModules: base = base & "Module"
  result = base
  var k = 2
  while result in taken:
    result = base & $k
    inc k
  taken.incl result

# =============================================================================
# Building a module against the modules it imports
# =============================================================================

proc adoptForeignType(local, home: TypeInfo, module: string) =
  ## `local`, the importer's copy of a foreign type, becomes its home
  ## model's: the same Tuck names, members and statics.
  local.name = home.name
  local.fields = home.fields
  local.methods = home.methods
  local.statics = home.statics
  local.ctors = home.ctors
  local.variants = home.variants
  local.enumMembers = home.enumMembers
  local.staticVars = @[]
  local.staticFields = @[]
  local.staticInits = @[]
  local.foreign = module

proc errIdCode(name: string): uint16 =
  ## Tuck's code for a fieldless variant (`module/Enum.Variant`): FNV-1a
  ## folded to 16 bits, as tuck's ast_query.errIdCode computes it.
  var h = 2166136261'u32
  for c in name:
    h = (h xor uint32(c)) * 16777619'u32
  uint16((h xor (h shr 16)) and 0xFFFF'u32)

proc avoidVariantCodeCollisions(m: Model, module: string, seen: var Table[uint16, string]) =
  ## Tuck carries every fieldless variant of a program (an enum's members, a
  ## sum's payload-free variants) as a 16-bit code of its full name, and
  ## refuses two that share one. Across a large project two do (Heaps:
  ## `hxslSplitter/TGlobal.Texture` and `hxdEvent/EventKind.ERelease`), so
  ## the second one met is renamed (`Texture2`). Its text, where printed, is
  ## the source's. Modules are built dependencies first: an importer adopts
  ## the new name.
  proc place(seen: var Table[uint16, string], module: string, ti: TypeInfo,
             name: var string, taken: HashSet[string]) =
    var cand = name
    var n = 2
    while true:
      let full = module & "/" & ti.name & "." & cand
      let code = errIdCode(full)
      if code notin seen or seen[code] == full:
        seen[code] = full
        name = cand
        return
      cand = name & $n
      inc n
      while cand in taken:
        cand = name & $n
        inc n
  var types: seq[TypeInfo]
  for ti in m.types.values:
    if ti.foreign.len == 0 and ti.kind in {tyEnum, tySum} and ti.genericParams.len == 0:
      types.add ti
  for ti in m.instances.values:
    if ti.foreign.len == 0: types.add ti
  for ti in types:
    var taken: HashSet[string]
    for (_, nm) in ti.enumMembers: taken.incl nm
    for v in ti.variants: taken.incl v.name
    for i in 0 ..< ti.enumMembers.len:
      var nm = ti.enumMembers[i].name
      place(seen, module, ti, nm, taken)
      ti.enumMembers[i].name = nm
    for i in 0 ..< ti.variants.len:
      if ti.variants[i].fields.len > 0: continue
      var nm = ti.variants[i].name
      place(seen, module, ti, nm, taken)
      ti.variants[i].name = nm

proc renameShadowing(m: Model) =
  ## A module-level fn of this module named like a foreign one it can call
  ## (an imported type's static, constructor or member, an imported fn):
  ## Tuck would take the name for the local one, so the local one is renamed.
  ## (Haxe's `Int32.ucompare` and `Int64.ucompare` are both `ucompare`.)
  ## A local method keeps its name when it is a foreign type's member's: it
  ## may be what satisfies an imported interface.
  var foreignFns, foreignMembers: NameSet
  for ti in m.types.values:
    if ti.foreign.len == 0: continue
    for f in ti.statics: foreignFns.incl f.name
    for f in ti.ctors: foreignFns.incl f.name
    for f in ti.methods: foreignMembers.incl f.name
    for fld in ti.fields: foreignMembers.incl fld.name
  for fs in m.fns.values:
    for f in fs:
      if f.foreign.len > 0: foreignFns.incl f.name
  for c in m.consts.values:
    if c.foreign.len > 0: foreignFns.incl c.name
  var taken = m.taken
  for ti in m.types.values:
    if ti.foreign.len > 0: continue
    for f in ti.statics & ti.ctors:
      if f.name in foreignFns or f.name in foreignMembers:
        f.name = taken.fresh(f.name & "Own")
    for f in ti.methods:
      if f.name in foreignFns: f.name = taken.fresh(f.name & "Own")
  for fs in m.fns.values:
    for f in fs:
      if f.foreign.len == 0 and (f.name in foreignFns or f.name in foreignMembers):
        f.name = taken.fresh(f.name & "Own")
  m.taken = taken

proc translateProject*(files: seq[string], asts: seq[XLangNode], root: string,
                       notes: var seq[string],
                       progress: proc (i, n: int, module: string, units: int) = nil):
                       seq[ProjectModule] =
  ## The project's modules, each with its Tuck text. `asts` are the lowered
  ## trees of `files`, in order; `root` is the directory module paths are
  ## relative to.
  refsCache.clear()
  # 1. units: a file each, but a Go package (a directory) is one
  var units: seq[Unit]
  var unitOfDir: Table[string, int]
  for i, f in files:
    let ast = asts[i]
    let lang = if ast.kind == xnkFile: ast.sourceLang.toLowerAscii else: ""
    let decls = if ast.kind == xnkFile: ast.moduleDecls else: @[ast]
    var u: int
    if lang == "go" and f.parentDir in unitOfDir:
      u = unitOfDir[f.parentDir]
    else:
      u = units.len
      units.add Unit(path: f.unitPath(root), lang: lang)
      if lang == "go":
        unitOfDir[f.parentDir] = u
        units[u].path = f.parentDir.unitPath(root) & "." & "package"
    units[u].files.add f
    for d in decls.topDecls:
      units[u].decls.add d
      if d.kind == xnkImport: units[u].imports.add d.importPath
      let n = d.boundName
      if n.len > 0: units[u].declared.mgetOrPut(n, @[]).add d
  # 2. who declares each name, and what each unit uses of others
  var declarers: Table[string, seq[int]]
  var edges: seq[HashSet[int]]
  var uses: seq[Table[string, int]]   # per unit: name → the unit it is from
  proc index() =
    declarers.clear()
    for i, u in units:
      for n in u.declared.keys: declarers.mgetOrPut(n, @[]).add i
    edges = newSeq[HashSet[int]](units.len)
    uses = newSeq[Table[string, int]](units.len)
    for i, u in units:
      var refs: HashSet[string]
      for d in u.decls: refsOf(d, refs)
      for n in refs:
        if n in u.declared or n notin declarers: continue
        let c = choose(u, declarers[n], units)
        if c == i: continue
        uses[i][n] = c
        edges[i].incl c
  index()
  # A type name two files declare (h2d.Object, h3d.scene.Object) is made
  # unique across the project: merged into one module by a cycle they would
  # be one type (`class Light extends Light`), and a module importing both
  # could not tell them apart. The first file keeps it; each other takes the
  # shortest qualified name that is free (`PbrLight`, `ScenePbrLight`, ...),
  # and every reference is renamed as the declaration it resolves to.
  var renames: Table[(int, string), string]
  var allNames: HashSet[string]
  for n in declarers.keys: allNames.incl n
  for n in declarers.keys.toSeq.sorted:
    var typeUnits: seq[int]
    for c in declarers[n]:
      for d in units[c].declared[n]:
        if d.isTypeDecl and c notin typeUnits: typeUnits.add c
    if typeUnits.len < 2: continue
    typeUnits.sort(proc (a, b: int): int = cmp(units[a].path, units[b].path))
    for c in typeUnits[1 .. ^1]:
      let parts = units[c].path.split('.')
      var k = 2
      var nn = ""
      while k <= parts.len + 1:
        let pre = if k - 1 <= parts.len - 1: parts[max(0, parts.len - k) ..< parts.len - 1]
                  else: parts[0 ..< parts.len - 1]
        var cand = ""
        for p in pre: cand.add typeName(p)
        cand.add n
        if cand notin allNames:
          nn = cand
          break
        inc k
      if nn.len == 0:
        nn = n & $c
      allNames.incl nn
      renames[(c, n)] = nn
  if renames.len > 0:
    for i, u in units:
      var local: Table[string, string]   # name as written here → its new name
      for n in u.declared.keys:
        if (i, n) in renames: local[n] = renames[(i, n)]
      for n, c in uses[i]:
        if (c, n) in renames: local[n] = renames[(c, n)]
      if local.len == 0: continue
      for d in u.decls:
        walkAll(d, proc (k: XLangNode) =
          case k.kind
          of xnkIdentifier:
            if k.identName in local: k.identName = local[k.identName]
          of xnkNamedType:
            if k.typeName in local: k.typeName = local[k.typeName]
          of xnkGenericType:
            if k.genericTypeName in local: k.genericTypeName = local[k.genericTypeName]
          of xnkVariantPattern:
            if k.patTypeName in local: k.patTypeName = local[k.patTypeName]
          of xnkClassDecl, xnkStructDecl, xnkInterfaceDecl:
            if k.typeNameDecl in local and (i, k.typeNameDecl) in renames:
              k.typeNameDecl = local[k.typeNameDecl]
          of xnkEnumDecl:
            if k.enumName in local and (i, k.enumName) in renames: k.enumName = local[k.enumName]
          of xnkSumTypeDecl:
            if k.sumName in local and (i, k.sumName) in renames: k.sumName = local[k.sumName]
          of xnkTypeAlias:
            if k.aliasName in local and (i, k.aliasName) in renames: k.aliasName = local[k.aliasName]
          else: discard)
      units[i].declared.clear()
      for d in units[i].decls:
        let n = d.boundName
        if n.len > 0: units[i].declared.mgetOrPut(n, @[]).add d
    for (key, nn) in renames.pairs:
      notes.add "type " & key[1] & " of " & units[key[0]].path & " is " & nn &
                " here (another file declares " & key[1] & ")"
    index()
  # An interface and the objects that satisfy it share a module: across
  # modules, Tuck's generated `iface_variants` module trips the error policy
  # of std's finished libraries (tests/tuck/defects/interface_across_modules).
  # A reverse edge makes them one cycle.
  for i, u in units:
    for d in u.decls:
      if d.kind notin {xnkClassDecl, xnkStructDecl}: continue
      for b in d.baseTypes:
        let bn = (if b.kind == xnkNamedType: b.typeName
                  elif b.kind == xnkGenericType: b.genericTypeName else: "").lastPart
        if bn notin uses[i]: continue
        let c = uses[i][bn]
        for bd in units[c].declared.getOrDefault(bn, @[]):
          if bd.kind == xnkInterfaceDecl: edges[c].incl i
  # 3. cycles: one module each
  let comps = tarjan(units.len, edges)
  var groupOf = newSeq[int](units.len)
  for g, comp in comps:
    for u in comp: groupOf[u] = g
  var taken: HashSet[string]
  var names: seq[string]
  for comp in comps: names.add moduleName(units[comp[0]].path, taken)
  for comp in comps:
    if comp.len > 1:
      var ps: seq[string]
      for u in comp: ps.add units[u].path
      notes.add "one module, " & names[groupOf[comp[0]]] & ", for an import cycle: " &
                ps.join(", ")
  # 4. each module, dependencies first
  var models = newSeq[Model](comps.len)
  var variantCodes: Table[uint16, string]   # every fieldless variant's code so far
  var mutators: HashSet[string]   # every method found to change its object so far
  for g, comp in comps:
    if progress != nil: progress(g, comps.len, names[g], comp.len)
    var own: seq[XLangNode]
    var ownNames: HashSet[string]
    for u in comp:
      own.add units[u].decls
      for n in units[u].declared.keys: ownNames.incl n
    # the foreign names this module uses, and the types those need in turn
    var foreignTypes: Table[string, int]   # name → home group
    var foreignValues: Table[string, int]
    var queue: seq[(int, string)]          # (unit it is from, name)
    for u in comp:
      for n, c in uses[u]:
        if groupOf[c] != g and n notin ownNames: queue.add (c, n)
    # the foreign classes this module's classes inherit from (directly or
    # through each other): Tuck has no inheritance, so their methods are
    # copied into the subclasses, bodies included. Every other foreign type
    # is needed for its shape only.
    var bases: HashSet[string]
    proc baseNamesOf(d: XLangNode): seq[string] =
      if d.kind in {xnkClassDecl, xnkStructDecl}:
        for b in d.baseTypes:
          let bn = (if b.kind == xnkNamedType: b.typeName
                    elif b.kind == xnkGenericType: b.genericTypeName else: "").lastPart
          if bn.len > 0: result.add bn
    var pending: seq[(int, string)]
    for u in comp:
      for d in units[u].decls:
        for bn in d.baseNamesOf:
          if bn notin ownNames and bn in uses[u]: pending.add (uses[u][bn], bn)
    while pending.len > 0:
      let (c, bn) = pending.pop()
      if bn in bases: continue
      bases.incl bn
      for d in units[c].declared.getOrDefault(bn, @[]):
        for b2 in d.baseNamesOf:
          if b2 in units[c].declared: pending.add (c, b2)
          elif b2 in uses[c]: pending.add (uses[c][b2], b2)
    var seen: HashSet[string]
    while queue.len > 0:
      let (c, n) = queue.pop()
      if n in seen or n in ownNames: continue
      seen.incl n
      var isType = false
      for d in units[c].declared.getOrDefault(n, @[]):
        if d.isTypeDecl: isType = true
      if isType:
        foreignTypes[n] = groupOf[c]
        # what the type is made of: its bases, fields' and methods' types
        var refs: HashSet[string]
        for d in units[c].declared[n]:
          declRefs(d, n in bases, refs)
        for r in refs:
          if r == n or r in seen: continue
          if r in units[c].declared:
            if groupOf[c] != g: queue.add (c, r)
          elif r in uses[c] and groupOf[uses[c][r]] != g:
            queue.add (uses[c][r], r)
      else:
        foreignValues[n] = groupOf[c]
    var decls = own
    for n, hg in foreignTypes:
      for u in comps[hg]:
        for d in units[u].declared.getOrDefault(n, @[]):
          if d.isTypeDecl:
            if n in bases:
              var copy: XLangNode
              deepCopy(copy, d)
              decls.add copy
            else:
              decls.add shapeOf(d)
    let lang = units[comp[0]].lang
    let file = XLangNode(kind: xnkFile, fileName: names[g] & ".xljs", sourceLang: lang,
                         moduleDecls: decls)
    let m = build(file)
    var imports: HashSet[string]
    # foreign types: their home model's
    for n, hg in foreignTypes:
      if n in m.types and n in models[hg].types:
        adoptForeignType(m.types[n], models[hg].types[n], names[hg])
        imports.incl names[hg]
        for k, c in models[hg].classConsts:
          if k.startsWith(n & "."):
            var fc = c
            fc.foreign = names[hg]
            m.classConsts[k] = fc
    # foreign fns and constants: the home model's own
    for n, hg in foreignValues:
      let home = models[hg]
      if n in home.fns and n notin m.fns:
        # shared: the home module was emitted first, so marking them now
        # changes nothing there
        for f in home.fns[n]: f.foreign = names[hg]
        m.fns[n] = home.fns[n]
        imports.incl names[hg]
      elif n in home.consts and n notin m.consts:
        var c = home.consts[n]
        c.foreign = names[hg]
        m.consts[n] = c
        imports.incl names[hg]
    m.projectImports = imports.items.toSeq.sorted
    renameShadowing(m)
    avoidVariantCodeCollisions(m, names[g], variantCodes)
    models[g] = m
    m.foreignMutators = mutators
    let e = newEmitter(m)
    for n in e.mutatorNames: mutators.incl n
    var header = @["Generated by the XLang transpiler (Tuck backend), project mode, from:"]
    for u in comp:
      for f in units[u].files: header.add "  " & f.relativePath(root)
    if lang.len > 0: header.add "Source language: " & lang
    let code = e.emitModule(header)
    var srcFiles: seq[string]
    for u in comp: srcFiles.add units[u].files
    result.add ProjectModule(name: names[g], files: srcFiles, code: code)
