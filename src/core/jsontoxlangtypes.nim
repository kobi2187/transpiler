import std/[json, jsonutils, macros, strutils, tables]
import xlangtypes, xlang_schema


proc stripBOM(s: string): string =
  ## Strip UTF-8 BOM if present
  if s.len >= 3 and s[0] == '\xEF' and s[1] == '\xBB' and s[2] == '\xBF':
    return s[3..^1]
  return s

proc setDefaultEnumFields(node: var XLangNode) =
  ## Recursively set default values for optional enum fields in member access expressions
  case node.kind
  of xnkMemberAccessExpr:
    # These fields might not exist in JSON, set defaults if needed
    if not node.isEnumAccess:
      node.isEnumAccess = false
    if node.enumTypeName == "":
      node.enumTypeName = ""
    if node.enumFullName == "":
      node.enumFullName = ""
    setDefaultEnumFields(node.memberExpr)
  else:
    # Recursively process all child nodes based on kind
    discard  # Handled by normal parsing

macro defaultNodeOfKind(k: typed): untyped =
  ## `case k` with one arm per kind, each building `XLangNode(kind: <that kind>)`:
  ## a runtime discriminator cannot pick a branch whose fields have defaults.
  let impl = getTypeImpl(k)
  result = nnkCaseStmt.newTree(k)
  for i in 1..<impl.len:
    let sym = impl[i]
    result.add nnkOfBranch.newTree(sym, quote do: XLangNode(kind: `sym`))

var defaultFieldsCache: Table[XLangNodeKind, JsonNode]

proc defaultFields(kind: XLangNodeKind): JsonNode =
  ## Every field of `kind`'s branch at its zero value (Options none, refs nil),
  ## as the JSON the loader expects.
  if kind notin defaultFieldsCache:
    let node: XLangNode = defaultNodeOfKind(kind)
    defaultFieldsCache[kind] = node.toJson(ToJsonOptions(enumMode: joptEnumString))
  defaultFieldsCache[kind]

proc fillMissingFields(j: JsonNode, kindStr: string) =
  ## A producer may omit a field at its zero value (the xlang text format does,
  ## and a field added to xlangtypes after a parser was written is absent from
  ## that parser's output). std/json's `to` refuses a missing key, so fill each
  ## one from the kind's defaults. Present keys are never touched.
  var kind: XLangNodeKind
  try:
    kind = parseEnum[XLangNodeKind](kindStr)
  except ValueError:
    return  # an unknown kind fails in `to`, with its own message
  for key, val in defaultFields(kind).pairs:
    if key != "kind" and not j.hasKey(key):
      j[key] = val.copy()

proc parseXLangJson*(filePath: string): XLangNode =
  ## Parse XLang AST from a JSON file
  ## Returns the root XLangNode
  ## Note: Relies on natural failures when JSON fields don't match type definitions
  ## Option fields will be none if JSON field name is wrong, causing errors downstream
  var jsonString = readFile(filePath).stripBOM()
  var jsonNode = jsonString.parseJson()

  # The producer's output against the schema, before anything is filled in:
  # a wrong kind, shape or operator fails the load, listing every one; a field
  # the schema does not have is reported, since its value would be dropped.
  var fatal, extra: seq[string]
  for p in checkSchema(jsonNode):
    if " has no field `" in p: extra.add p else: fatal.add p
  # a required child that is absent would be nil, which a later stage
  # dereferences: the input is broken, so say so here
  fatal.add requiredNodesMissing(jsonNode)
  if extra.len > 0:
    stderr.writeLine "warning: ", filePath, ": ", extra.len,
                     " field(s) not in the XLang schema, ignored:"
    for p in extra[0 ..< min(extra.len, 5)]: stderr.writeLine "  ", p
    if extra.len > 5: stderr.writeLine "  ... (tools/xljs_check lists all)"
  if fatal.len > 0:
    var msg = $fatal.len & " schema violation(s):"
    for p in fatal[0 ..< min(fatal.len, 20)]: msg.add "\n  " & p
    if fatal.len > 20: msg.add "\n  ... (tools/xljs_check lists all)"
    raise newException(IOError, "Failed to load " & filePath & ": " & msg)

  # Add default fields to all nodes
  proc addDefaultsToJson(j: var JsonNode) =
    if j.kind == JObject:
      if j.hasKey("kind") and j["kind"].kind == JString:
        let kindStr = j["kind"].getStr()

        # Add UUID fields if missing (will be generated later)
        if not j.hasKey("id"):
          j["id"] = newJNull()
        if not j.hasKey("parentId"):
          j["parentId"] = newJNull()

        # Add enum-specific fields for memberAccessExpr
        if kindStr == "xnkMemberAccessExpr":
          if not j.hasKey("isEnumAccess"):
            j["isEnumAccess"] = %false
          if not j.hasKey("enumTypeName"):
            j["enumTypeName"] = %""
          if not j.hasKey("enumFullName"):
            j["enumFullName"] = %""

        # Add property-specific fields for xnkExternal_Property
        if kindStr == "xnkExternal_Property":
          if not j.hasKey("extPropVisibility"):
            j["extPropVisibility"] = %"public"
          if not j.hasKey("extPropIsStatic"):
            j["extPropIsStatic"] = %false
          if not j.hasKey("extPropHasGetter"):
            j["extPropHasGetter"] = %false
          if not j.hasKey("extPropHasSetter"):
            j["extPropHasSetter"] = %false

        # Add method-specific fields for xnkMethodDecl
        if kindStr == "xnkMethodDecl":
          if not j.hasKey("receiver"):
            j["receiver"] = newJNull()

        # Add field-specific fields for xnkFieldDecl
        if kindStr == "xnkFieldDecl":
          if not j.hasKey("fieldModifiers"):
            j["fieldModifiers"] = newJNull()

        # Import fields added after several parsers were written:
        # a plain `import path` binds the module as a namespace
        if kindStr == "xnkImport":
          if not j.hasKey("importKind"):
            j["importKind"] = %"ikNamespace"
          if not j.hasKey("importBindings"):
            j["importBindings"] = newJArray()

        # Fix Go type case default - extTypeCaseTypes can be null for default case
        if kindStr == "xnkExternal_GoTypeCase":
          if j.hasKey("extTypeCaseTypes") and j["extTypeCaseTypes"].kind == JNull:
            j["extTypeCaseTypes"] = newJArray()

        # Everything else still missing takes its zero value
        fillMissingFields(j, kindStr)

      for key, val in j.mpairs:
        addDefaultsToJson(val)
    elif j.kind == JArray:
      for item in j.mitems:
        addDefaultsToJson(item)

  addDefaultsToJson(jsonNode)

  try:
    result = jsonNode.to(XLangNode)
  except JsonParsingError as e:
    raise newException(IOError, "Failed to parse JSON from " & filePath & ": " & e.msg)


