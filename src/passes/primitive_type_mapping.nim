## Primitive Type Mapping Pass
##
## Maps each source language's primitive types to their Nim equivalents
## This runs after transformations but before Nim AST conversion
##
## The tables below are per source language (`languageTypes`): Kotlin's
## `Int` and Java's `int` are int32, Go's and Nim's `int` stay `int`, Rust's
## `f64` is float64, and so on.

import core/xlangtypes
import core/helpers
import options, tables

# What each language's own primitive types are in Nim. A name a language
# does not list is left as written (a type of the program, or one a
# language's compat module declares). `int` is 32 bits in Java, C#, D and
# Haxe, the machine word in Go, Nim and PHP, unbounded in Python.
const commonTypes = {
  "String": "string", "string": "string", "bool": "bool", "Boolean": "bool",
  "void": "void", "Void": "void", "char": "char",
  "int8": "int8", "int16": "int16", "int32": "int32", "int64": "int64",
  "uint8": "uint8", "uint16": "uint16", "uint32": "uint32", "uint64": "uint64",
  "float32": "float32", "float64": "float64"
}.toTable

const jvmTypes = {   # Java, C#, D (as far as they agree)
  "int": "int32", "long": "int64", "short": "int16", "byte": "int8",
  "float": "float32", "double": "float64", "boolean": "bool",
  "Integer": "int32", "Long": "int64", "Short": "int16", "Byte": "int8",
  "Double": "float64", "Float": "float32", "Character": "char",
  "Object": "RootRef", "object": "RootRef"
}.toTable

proc languageTypes(lang: string): Table[string, string] =
  ## The table for source language `lang`: the common names, then its own.
  result = commonTypes
  var own: seq[(string, string)]
  case lang
  of "java", "": own = @[]
  of "csharp":
    own = @[("byte", "uint8"), ("sbyte", "int8"), ("ushort", "uint16"), ("uint", "uint32"),
            ("ulong", "uint64"), ("decimal", "float64"), ("nint", "int"), ("nuint", "uint")]
  of "d":
    own = @[("ubyte", "uint8"), ("ushort", "uint16"), ("uint", "uint32"), ("ulong", "uint64"),
            ("real", "float64"), ("size_t", "uint"), ("ptrdiff_t", "int"), ("dchar", "Rune"),
            ("wchar", "uint16")]
  of "go":
    own = @[("int", "int"), ("uint", "uint"), ("byte", "uint8"), ("rune", "int32"),
            ("float32", "float32"), ("float64", "float64"), ("uintptr", "uint"),
            ("error", "GoError")]
  of "nim":
    own = @[("int", "int"), ("uint", "uint"), ("float", "float"), ("byte", "byte")]
  of "rust":
    own = @[("i8", "int8"), ("i16", "int16"), ("i32", "int32"), ("i64", "int64"),
            ("u8", "uint8"), ("u16", "uint16"), ("u32", "uint32"), ("u64", "uint64"),
            ("isize", "int"), ("usize", "uint"), ("f32", "float32"), ("f64", "float64"),
            ("str", "string"), ("char", "Rune")]
  of "kotlin", "scala":
    own = @[("Int", "int32"), ("Long", "int64"), ("Short", "int16"), ("Byte", "int8"),
            ("Double", "float64"), ("Float", "float32"), ("Char", "char"),
            ("Unit", "void"), ("Any", "RootRef"), ("AnyRef", "RootRef")]
  of "crystal":
    own = @[("Int8", "int8"), ("Int16", "int16"), ("Int32", "int32"), ("Int64", "int64"),
            ("UInt8", "uint8"), ("UInt16", "uint16"), ("UInt32", "uint32"), ("UInt64", "uint64"),
            ("Float32", "float32"), ("Float64", "float64"), ("Bool", "bool"), ("Char", "Rune"),
            ("Nil", "void")]
  of "haxe":
    own = @[("Int", "int32"), ("Float", "float64"), ("Bool", "bool"), ("UInt", "uint32")]
  of "python":
    own = @[("int", "int"), ("float", "float64"), ("str", "string"), ("None", "void")]
  of "typescript":
    own = @[("number", "float64"), ("boolean", "bool"), ("bigint", "int64"), ("any", "RootRef")]
  of "php":
    own = @[("int", "int"), ("float", "float64"), ("mixed", "RootRef")]
  else: own = @[]
  if lang in ["java", "csharp", "d", "kotlin", "scala", "haxe", "crystal", ""]:
    for k, v in jvmTypes: result[k] = v
  for (k, v) in own: result[k] = v

var typesOfFile: Table[string, string]   # the table for the file being mapped

proc mapPrimitiveType(typeName: string): string =
  ## Map a primitive type name to its Nim equivalent
  if typesOfFile.hasKey(typeName):
    return typesOfFile[typeName]
  return typeName

proc mapTypesInNode(node: var XLangNode) =
  ## Map primitive types in an XLang node (mutates in place)
  if node.isNil:
    return

  case node.kind
  # Named types - map the type name
  of xnkNamedType:
    node.typeName = mapPrimitiveType(node.typeName)

  # Array types - map the element type
  of xnkArrayType:
    mapTypesInNode(node.elementType)

  # Pointer types - map the target type
  of xnkPointerType, xnkReferenceType:
    mapTypesInNode(node.referentType)

  # Generic types - map type name and arguments
  of xnkGenericType:
    node.genericTypeName = mapPrimitiveType(node.genericTypeName)
    for arg in node.genericArgs.mitems:
      mapTypesInNode(arg)

  # Generic name (C# specific) - map identifier and arguments
  of xnkGenericName:
    node.genericNameIdentifier = mapPrimitiveType(node.genericNameIdentifier)
    for arg in node.genericNameArgs.mitems:
      mapTypesInNode(arg)

  # Function types - map parameter and return types
  of xnkFuncType:
    for param in node.funcParams.mitems:
      mapTypesInNode(param)
    if node.funcReturnType.isSome:
      var retType = node.funcReturnType.get
      mapTypesInNode(retType)
      node.funcReturnType = some(retType)

  # Variable/field declarations - map their types
  of xnkVarDecl, xnkLetDecl, xnkConstDecl:
    if node.declType.isSome:
      var declType = node.declType.get
      mapTypesInNode(declType)
      node.declType = some(declType)

  of xnkFieldDecl:
    if not node.fieldType.isNil:
      mapTypesInNode(node.fieldType)

  # Function declarations - map return type and parameters
  of xnkFuncDecl:
    if node.returnType.isSome:
      var retType = node.returnType.get
      mapTypesInNode(retType)
      node.returnType = some(retType)
    for param in node.params.mitems:
      mapTypesInNode(param)

  # Method declarations - use method-specific fields
  of xnkMethodDecl:
    if node.mreturnType.isSome:
      var retType = node.mreturnType.get
      mapTypesInNode(retType)
      node.mreturnType = some(retType)
    for param in node.mparams.mitems:
      mapTypesInNode(param)

  # Class/struct/interface members - map recursively
  of xnkClassDecl, xnkStructDecl:
    for member in node.members.mitems:
      mapTypesInNode(member)
    for baseType in node.baseTypes.mitems:
      mapTypesInNode(baseType)

  of xnkInterfaceDecl:
    for member in node.members.mitems:
      mapTypesInNode(member)
    for baseType in node.baseTypes.mitems:
      mapTypesInNode(baseType)

  else:
    discard

  # Note: apply_to_kids is used by the transformation passes in each handled case above
  # This pass focuses on type names and type-bearing nodes

proc applyPrimitiveTypeMapping*(root: XLangNode): XLangNode =
  ## Apply primitive type mapping to entire XLang AST, by the file's
  ## source language. This is the main entry point for this pass
  result = root
  typesOfFile = languageTypes(if root != nil and root.kind == xnkFile: root.sourceLang else: "")

  # Apply recursively using applyToKids which handles the tree traversal
  applyToKids(result, mapTypesInNode)

  # Finally map the root
  mapTypesInNode(result)
