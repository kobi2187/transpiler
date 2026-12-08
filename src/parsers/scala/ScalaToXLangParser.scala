import scala.meta._
import scala.meta.parsers.Parsed
import java.io.{File, PrintWriter}
import java.nio.file.{Files, Paths}
import scala.collection.mutable

/**
 * Scala to XLang: reads Scala 2.13 with scalameta and writes the XLang JSON
 * that src/core/xlangtypes.nim defines (each kind's fields as named there,
 * each operator as the schema spells it: `add`, `lt`).
 *
 * How Scala's constructs are written in XLang:
 * - A block's value (its last expression) is the `return` of a def that
 *   returns one, and is pushed into each branch of a final `if`, `match` or
 *   `try`; a `val` bound to one is declared first and assigned in each
 *   branch. An `if` whose branches are single expressions is a ternary.
 * - A class's primary-constructor parameters are fields (public for a case
 *   class or a `val`/`var` parameter), assigned by its constructor, which then
 *   runs the template's field initialisers and statements in order. A case
 *   class gets the `toString` Scala generates (`Rect(2.0,3.0)`), and
 *   `Rect(2, 3)` without `new` constructs one.
 * - An object is a class of statics; a companion object's members are its
 *   class's statics. `object P extends App { body }` runs `body` as `main`.
 * - A sealed trait that only case objects extend is an enum, and a bare
 *   reference to one of them reads `Color.Red`.
 * - `for (x <- xs if p) body` is nested foreach loops with an `if` per
 *   guard; `for (...) yield e` is a comprehension.
 * - `1 to n` is the inclusive range, `0 until n` the range to n - 1; `k -> v`
 *   is a pair; any other non-operator infix call is a method call (of its
 *   right operand, for one ending in `:`). A tuple's `_1` is its element "0".
 * - Patterns are XLang patterns: `Rect(w, h)` a variant pattern naming the
 *   class (its fields in constructor order), `r: Rect` a type test (the class
 *   with any fields) bound to `r`, `Red` / `None` a bare one.
 * - `s"a $x"` is an interpolation; `_ * 2` a lambda with one parameter per
 *   `_`; `{ case ... }` a lambda over a match.
 */
object ScalaToXLangParser {

  private val statistics = mutable.Map[String, Int]()

  // Binary operator mapping: Scala syntax -> XLang BinaryOp, as the schema spells it (`add`)
  private val binaryOpMap = Map(
    // Arithmetic
    "+" -> "add",
    "-" -> "sub",
    "*" -> "mul",
    "/" -> "div",
    "%" -> "mod",

    // Bitwise
    "&" -> "bitand",
    "|" -> "bitor",
    "^" -> "bitxor",
    "<<" -> "shl",
    ">>" -> "shr",
    ">>>" -> "shru",

    // Comparison
    "==" -> "eq",
    "!=" -> "neq",
    "<" -> "lt",
    "<=" -> "le",
    ">" -> "gt",
    ">=" -> "ge",

    // Logical
    "&&" -> "and",
    "||" -> "or",

    // Compound assignment
    "+=" -> "adda",
    "-=" -> "suba",
    "*=" -> "mula",
    "/=" -> "diva",
    "%=" -> "moda",
    "&=" -> "bitanda",
    "|=" -> "bitora",
    "^=" -> "bitxora",
    "<<=" -> "shla",
    ">>=" -> "shra",
    ">>>=" -> "shrua"
  )

  // Unary operator mapping: Scala syntax -> XLang UnaryOp enum variant
  private val unaryOpMap = Map(
    "-" -> "neg",
    "+" -> "pos",
    "!" -> "not",
    "~" -> "bitnot"
  )

  def main(args: Array[String]): Unit = {
    if (args.length < 1 || args.length > 2) {
      System.err.println("Usage: scala ScalaToXLangParser FILE.scala | DIR [OUTDIR]")
      sys.exit(2)
    }
    val input = new File(args(0))
    if (!input.exists()) {
      System.err.println(s"${args(0)}: no such file or directory")
      sys.exit(2)
    }
    if (input.isDirectory) {
      sys.exit(processDirectory(input, new File(if (args.length > 1) args(1) else args(0))))
    }
    try {
      // UTF-8 whatever the platform's charset: a source's non-ASCII text
      // must reach the JSON as written
      System.setOut(new java.io.PrintStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), true, "UTF-8"))
      System.out.println(convertFile(input))
      printStatistics()
    } catch {
      case e: Throwable =>
        System.err.println(s"${args(0)}: ${reason(e)}")
        sys.exit(1)
    }
  }

  /** A hidden, dependency or build output directory: not entered (src/parsers/README.md). */
  private def skippedDir(name: String): Boolean =
    (name.startsWith(".") && name != "." && name != "..") ||
      Set("node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__")(name)

  private def reason(e: Throwable): String =
    Option(e.getMessage).filter(_.nonEmpty).getOrElse(e.getClass.getSimpleName).replace('\n', ' ')

  /** Every .scala file under dir, each to out/REL.xljs. A file that fails is
   *  logged and counted; the run goes on. Returns the exit status. */
  private def processDirectory(dir: File, out: File): Int = {
    def walk(d: File): Seq[File] = {
      val (dirs, files) = Option(d.listFiles()).map(_.toSeq).getOrElse(Seq.empty).partition(_.isDirectory)
      files.filter(_.getName.endsWith(".scala")) ++ dirs.filterNot(x => skippedDir(x.getName)).flatMap(walk)
    }
    val base = dir.toPath
    val files = walk(dir).map(f => base.relativize(f.toPath).toString).sorted
    val failures = mutable.ArrayBuffer[String]()
    for (rel <- files) {
      try {
        val json = convertFile(new File(dir, rel))
        val dest = new File(out, rel.replaceAll("\\.scala$", ".xljs"))
        dest.getParentFile.mkdirs()
        Files.write(dest.toPath, json.getBytes("UTF-8"))
      } catch {
        case e: Throwable =>
          val msg = s"$rel: ${reason(e)}"
          System.err.println(s"FAIL $msg")
          failures += msg
      }
    }
    System.err.println(s"${files.size} files: ${files.size - failures.size} converted, ${failures.size} failed")
    failures.foreach(m => System.err.println(s"  $m"))
    if (failures.isEmpty) 0 else 1
  }

  /** One file's XLang text; a parse error is thrown as the file's failure. */
  private def convertFile(scalaFile: File): String = {
    val filePath = scalaFile.getAbsolutePath
    val src = scala.io.Source.fromFile(filePath, "UTF-8")
    val code = try src.mkString finally src.close()
    code.parse[Source] match {
      case Parsed.Success(tree) => toJson(convertToXLang(tree, filePath))
      case Parsed.Error(pos, message, _) =>
        throw new Exception(s"parse error at ${pos.startLine + 1}:${pos.startColumn + 1}: $message")
    }
  }

  private def printStatistics(): Unit = {
    if (statistics.nonEmpty) {
      System.err.println("\nScala AST Node Statistics:")
      System.err.println("=========================")
      statistics.toSeq.sortBy(_._1).foreach { case (key, count) =>
        System.err.println(f"$key%-25s: $count%d")
      }
      System.err.println("-------------------------")
      System.err.println(s"Total node types: ${statistics.size}")
    }
  }

  private def incrementStat(key: String): Unit = {
    statistics(key) = statistics.getOrElse(key, 0) + 1
  }


  // ===========================================================================
  // JSON
  // ===========================================================================

  private def toJson(value: Any, indent: Int = 0): String = {
    val indentStr = "  " * indent
    val nextIndentStr = "  " * (indent + 1)

    value match {
      case m: Map[_, _] =>
        if (m.isEmpty) "{}"
        else {
          val entries = m.map { case (k, v) =>
            s"""$nextIndentStr"$k": ${toJson(v, indent + 1)}"""
          }.mkString(",\n")
          s"{\n$entries\n$indentStr}"
        }
      case s: Seq[_] =>
        if (s.isEmpty) "[]"
        else {
          val entries = s.map(v => s"$nextIndentStr${toJson(v, indent + 1)}").mkString(",\n")
          s"[\n$entries\n$indentStr]"
        }
      case s: String => s""""${escapeJson(s)}""""
      case i: Int => i.toString
      case l: Long => l.toString
      case d: Double => d.toString
      case b: Boolean => b.toString
      case null => "null"
      case None => "null"
      case Some(v) => toJson(v, indent)
      case _ => s""""$value""""
    }
  }

  private def escapeJson(s: String): String = {
    val b = new StringBuilder
    s.foreach {
      case '\\' => b ++= "\\\\"
      case '"' => b ++= "\\\""
      case '\n' => b ++= "\\n"
      case '\r' => b ++= "\\r"
      case '\t' => b ++= "\\t"
      case c if c < ' ' => b ++= f"\\u${c.toInt}%04x"
      case c => b += c
    }
    b.toString
  }

  // ===========================================================================
  // Nodes
  // ===========================================================================

  private type Node = Map[String, Any]
  private type Sink = Node => Node

  private def node(kind: String, fields: (String, Any)*): Node = Map[String, Any]("kind" -> kind) ++ fields
  private def ident(name: String): Node = node("xnkIdentifier", "identName" -> name)
  private def block(stmts: Seq[Node]): Node = node("xnkBlockStmt", "blockBody" -> stmts)
  private def ret(v: Option[Node]): Node = node("xnkReturnStmt", "returnExpr" -> v)
  private def asgn(l: Node, r: Node): Node = node("xnkAsgn", "asgnLeft" -> l, "asgnRight" -> r)
  private def member(e: Node, name: String): Node =
    node("xnkMemberAccessExpr", "memberExpr" -> e, "memberName" -> name)
  private def call(callee: Node, args: Seq[Node], ctor: Boolean = false): Node =
    if (ctor) node("xnkCallExpr", "callee" -> callee, "args" -> args, "isConstructor" -> true)
    else node("xnkCallExpr", "callee" -> callee, "args" -> args)
  private def ifStmt(c: Node, body: Node, els: Option[Node]): Node =
    node("xnkIfStmt", "ifCondition" -> c, "ifBody" -> body,
         "elifBranches" -> Seq.empty[Node], "elseBody" -> els)
  private def binary(op: String, l: Node, r: Node): Node =
    node("xnkBinaryExpr", "binaryOp" -> op, "binaryLeft" -> l, "binaryRight" -> r)
  private def intLit(v: String): Node = node("xnkIntLit", "literalValue" -> v)
  private def strLit(v: String): Node = node("xnkStringLit", "literalValue" -> v)
  private def namedType(n: String): Node = node("xnkNamedType", "typeName" -> n)
  private def unknown(t: Tree): Node = {
    incrementStat("Unknown")
    node("xnkUnknown", "unknownData" -> t.syntax)
  }

  private def isPrivate(mods: Seq[Mod]): Boolean = mods.exists(_.is[Mod.Private])
  private def isProtected(mods: Seq[Mod]): Boolean = mods.exists(_.is[Mod.Protected])
  private def isPublic(mods: Seq[Mod]): Boolean = !isPrivate(mods) && !isProtected(mods)

  // ===========================================================================
  // What the whole file declares, read before anything is converted
  // ===========================================================================

  /** Classes and case classes: `Rect(2, 3)` without `new` constructs one. */
  private var classNames = Set.empty[String]
  /** `case object Red extends Color`, `Color` a sealed trait with nothing else
   *  extending it: an enum. Member name -> enum name. */
  private var enumOf = Map.empty[String, String]
  /** Enum name -> its members, in declaration order. */
  private var enumMembers = Map.empty[String, Seq[String]]
  /** The names `_` stands for in the anonymous function being converted. */
  private val placeholders = mutable.Stack[mutable.ArrayBuffer[String]]()
  private var tempCount = 0

  private def parentNames(templ: Template): Seq[String] =
    templ.inits.map(_.tpe.syntax.takeWhile(c => c != '[' && c != '('))

  private def collectDeclarations(tree: Tree): Unit = {
    classNames = tree.collect { case c: Defn.Class => c.name.value }.toSet
    val sealedTraits = tree.collect {
      case t: Defn.Trait if t.mods.exists(_.is[Mod.Sealed]) && t.templ.stats.isEmpty => t.name.value
    }.toSet
    val caseObjects = tree.collect {
      case o: Defn.Object if o.mods.exists(_.is[Mod.Case]) => (o.name.value, parentNames(o.templ))
    }
    val extendedByClass = tree.collect { case c: Defn.Class => parentNames(c.templ) }.flatten.toSet
    val enums = sealedTraits.filter(t => !extendedByClass.contains(t) &&
                                         caseObjects.exists(_._2.contains(t)))
    enumMembers = enums.map(e => e -> caseObjects.filter(_._2.contains(e)).map(_._1)).toMap
    enumOf = for ((e, ms) <- enumMembers; m <- ms) yield m -> e
  }

  private def isEnumMember(o: Defn.Object): Boolean =
    o.mods.exists(_.is[Mod.Case]) && enumOf.contains(o.name.value)

  // ===========================================================================
  // File, declarations
  // ===========================================================================

  private def convertToXLang(tree: Source, filePath: String): Map[String, Any] = {
    incrementStat("Source")
    collectDeclarations(tree)
    Map(
      "kind" -> "xnkFile",
      "fileName" -> new File(filePath).getName,
      "sourceLang" -> "scala",
      "moduleDecls" -> convertStats(tree.stats)
    )
  }

  /** A scope's declarations: a class and its companion object are one type,
   *  the object's members its statics; an enum's case objects are its members. */
  private def convertStats(stats: Seq[Stat]): Seq[Node] = {
    val classes = stats.collect { case c: Defn.Class => c.name.value }.toSet
    val companions = stats.collect {
      case o: Defn.Object if classes.contains(o.name.value) => o.name.value -> o
    }.toMap
    stats.flatMap {
      case pkg: Pkg =>
        incrementStat("Package")
        Seq(node("xnkNamespace", "namespaceName" -> pkg.ref.syntax,
                 "namespaceBody" -> convertStats(pkg.stats)))
      case imp: Import => convertImport(imp)
      case cls: Defn.Class => Seq(convertClass(cls, companions.get(cls.name.value)))
      case trt: Defn.Trait if enumMembers.contains(trt.name.value) => Seq(convertEnum(trt))
      case trt: Defn.Trait => Seq(convertTrait(trt))
      case o: Defn.Object if companions.contains(o.name.value) => Seq.empty
      case o: Defn.Object if isEnumMember(o) => Seq.empty
      case o: Defn.Object if enumMembers.contains(o.name.value) &&
                             o.templ.stats.forall { case x: Defn.Object => isEnumMember(x); case _ => false } =>
        Seq.empty   // the enum's companion, holding only its members
      case o: Defn.Object => Seq(convertObject(o))
      case d: Defn.Def => Seq(convertFunc(d))
      case v: Defn.Val => convertLocalVal(v.pats, v.decltpe, Some(v.rhs), mutable = false)
      case v: Defn.Var => convertLocalVal(v.pats, v.decltpe, v.rhs, mutable = true)
      case t: Defn.Type => Seq(convertTypeAlias(t))
      case other => Seq(unknown(other))
    }
  }

  private def convertImport(imp: Import): Seq[Node] = {
    incrementStat("Import")
    imp.importers.flatMap { importer =>
      val ref = importer.ref.syntax
      importer.importees.map {
        case Importee.Wildcard() =>
          node("xnkImport", "importPath" -> ref, "importKind" -> "ikNamespace")
        case Importee.Rename(name, rename) =>
          node("xnkImport", "importPath" -> s"$ref.${name.value}", "importAlias" -> rename.value)
        case i => node("xnkImport", "importPath" -> s"$ref.${i.syntax}")
      }
    }
  }

  private def genericParams(tparams: Seq[Type.Param]): Seq[Node] =
    tparams.map(t => node("xnkGenericParameter", "genericParamName" -> t.name.value,
                          "genericParamConstraints" -> Seq.empty[Node], "bounds" -> Seq.empty[Node]))

  private def typeDecl(kind: String, name: String, mods: Seq[Mod], bases: Seq[Node],
                       members: Seq[Node], static: Boolean, abstr: Boolean): Node =
    node(kind,
      "typeNameDecl" -> name,
      "baseTypes" -> bases,
      "members" -> members,
      "typeIsStatic" -> static,
      "typeIsFinal" -> mods.exists(_.is[Mod.Final]),
      "typeIsAbstract" -> abstr,
      "typeIsPrivate" -> isPrivate(mods),
      "typeIsProtected" -> isProtected(mods),
      "typeIsPublic" -> isPublic(mods))

  private def field(name: String, tpe: Option[Type], init: Option[Node], mods: Seq[Mod],
                    static: Boolean, immutable: Boolean, forcePrivate: Boolean = false): Node =
    node("xnkFieldDecl",
      "fieldName" -> name,
      "fieldType" -> tpe.map(convertType).getOrElse(namedType("Any")),
      "fieldInitializer" -> init,
      "fieldIsStatic" -> static,
      "fieldIsFinal" -> immutable,
      "fieldIsVolatile" -> false,
      "fieldIsTransient" -> false,
      "fieldIsPrivate" -> (forcePrivate || isPrivate(mods)),
      "fieldIsProtected" -> isProtected(mods),
      "fieldIsPublic" -> (!forcePrivate && isPublic(mods)))

  /** A class: its primary constructor's parameters are fields, and the
   *  constructor assigns them, then runs the template's field initialisers
   *  and statements in order, as Scala does. A case class's parameters are
   *  public, and it gets the `toString` Scala generates for it. */
  private def convertClass(cls: Defn.Class, companion: Option[Defn.Object]): Node = {
    incrementStat("ClassDecl")
    val isCase = cls.mods.exists(_.is[Mod.Case])
    val params = cls.ctor.paramss.flatten.toSeq
    val members = mutable.ArrayBuffer[Node]()
    val init = mutable.ArrayBuffer[Node]()
    for (p <- params) {
      val visible = isCase || p.mods.exists(m => m.is[Mod.ValParam] || m.is[Mod.VarParam])
      val mutable_ = p.mods.exists(_.is[Mod.VarParam])
      members += field(p.name.value, p.decltpe, None, p.mods, static = false,
                       immutable = !mutable_, forcePrivate = !visible)
      init += asgn(member(node("xnkThisExpr"), p.name.value), ident(p.name.value))
    }
    for (s <- cls.templ.stats) s match {
      case v: Defn.Val =>
        for (n <- patNames(v.pats)) members += field(n, v.decltpe, None, v.mods, static = false, immutable = true)
        init ++= fieldInit(v.pats, v.rhs)
      case v: Defn.Var =>
        for (n <- patNames(v.pats)) members += field(n, v.decltpe, None, v.mods, static = false, immutable = false)
        v.rhs.foreach(r => init ++= fieldInit(v.pats, r))
      case t: Term => init ++= convertStat(t)
      case other => members ++= convertMember(other, static = false)
    }
    if (isCase && !cls.templ.stats.exists { case d: Defn.Def => d.name.value == "toString"; case _ => false })
      members += caseToString(cls.name.value, params.map(_.name.value))
    val base = cls.templ.inits.headOption.filter(_.argss.flatten.nonEmpty)
    if (params.nonEmpty || init.nonEmpty || base.nonEmpty) {
      members += node("xnkConstructorDecl",
        "constructorParams" -> params.map(convertParameter),
        "constructorInitializers" -> base.map(b => node("xnkBaseCall",
          "arguments" -> b.argss.flatten.map(convertExpr))).toSeq,
        "constructorBody" -> block(init.toSeq),
        "constructorIsPrivate" -> isPrivate(cls.ctor.mods),
        "constructorIsProtected" -> isProtected(cls.ctor.mods),
        "constructorIsPublic" -> isPublic(cls.ctor.mods))
    }
    companion.foreach(o => members ++= objectMembers(o))
    typeDecl("xnkClassDecl", cls.name.value, cls.mods, cls.templ.inits.map(i => convertType(i.tpe)),
             members.toSeq, static = false, abstr = cls.mods.exists(_.is[Mod.Abstract]))
  }

  /** `this.x = rhs` for a field declared `val x = rhs` (or a tuple of them). */
  private def fieldInit(pats: Seq[Pat], rhs: Term): Seq[Node] = pats match {
    case Seq(Pat.Var(n)) => valueStmts(rhs, v => asgn(member(node("xnkThisExpr"), n.value), v))
    case _ => Seq(unknown(rhs))
  }

  private def patNames(pats: Seq[Pat]): Seq[String] = pats.collect { case Pat.Var(n) => n.value }

  /** The `toString` a case class has: `Rect(2.0,3.0)`. */
  private def caseToString(name: String, params: Seq[String]): Node = {
    var text: Node = strLit(name + "(")
    params.zipWithIndex.foreach { case (p, i) =>
      if (i > 0) text = binary("add", text, strLit(","))
      text = binary("add", text, member(node("xnkThisExpr"), p))
    }
    text = binary("add", text, strLit(")"))
    method("toString", Seq.empty, Seq.empty, Some(namedType("String")),
           block(Seq(ret(Some(text)))), Seq.empty, static = false, abstr = false)
  }

  private def convertTrait(trt: Defn.Trait): Node = {
    incrementStat("TraitDecl")
    typeDecl("xnkInterfaceDecl", trt.name.value, trt.mods, trt.templ.inits.map(i => convertType(i.tpe)),
             trt.templ.stats.flatMap(s => convertMember(s, static = false)), static = false, abstr = true)
  }

  /** A sealed trait that only case objects extend: an enum. */
  private def convertEnum(trt: Defn.Trait): Node = {
    incrementStat("EnumDecl")
    val name = trt.name.value
    node("xnkEnumDecl",
      "enumName" -> name,
      "enumMembers" -> enumMembers(name).map(m => node("xnkEnumMember", "enumMemberName" -> m,
        "enumMemberValue" -> None, "enumMemberArgs" -> Seq.empty[Node])),
      "enumBody" -> Seq.empty[Node],
      "enumIsPrivate" -> isPrivate(trt.mods),
      "enumIsProtected" -> isProtected(trt.mods),
      "enumIsPublic" -> isPublic(trt.mods))
  }

  /** An object: a class of statics. `object P extends App { ... }` runs its
   *  body as `main`. */
  private def convertObject(obj: Defn.Object): Node = {
    incrementStat("ObjectDecl")
    typeDecl("xnkClassDecl", obj.name.value, obj.mods,
             obj.templ.inits.filterNot(_.tpe.syntax == "App").map(i => convertType(i.tpe)),
             objectMembers(obj), static = true, abstr = false)
  }

  private def objectMembers(obj: Defn.Object): Seq[Node] = {
    val isApp = obj.templ.inits.exists(_.tpe.syntax == "App")
    val body = mutable.ArrayBuffer[Node]()
    val members = obj.templ.stats.flatMap {
      case o: Defn.Object if isEnumMember(o) => Seq.empty
      case v: Defn.Val if isApp => body ++= convertStat(v); Seq.empty
      case v: Defn.Var if isApp => body ++= convertStat(v); Seq.empty
      case v: Defn.Val =>
        v.pats.collect { case Pat.Var(n) =>
          field(n.value, v.decltpe, Some(convertExpr(v.rhs)), v.mods, static = true, immutable = true) }
      case v: Defn.Var =>
        v.pats.collect { case Pat.Var(n) =>
          field(n.value, v.decltpe, v.rhs.map(convertExpr), v.mods, static = true, immutable = false) }
      case t: Term if isApp => body ++= convertStat(t); Seq.empty
      case other => convertMember(other, static = true)
    }
    if (isApp)
      members :+ method("main", Seq(node("xnkParameter", "paramName" -> "args",
          "paramType" -> Some(node("xnkGenericType", "genericTypeName" -> "Array", "genericBase" -> None,
            "genericArgs" -> Seq(namedType("String")))), "defaultValue" -> None)),
        Seq.empty, Some(namedType("Unit")), block(body.toSeq), Seq.empty, static = true, abstr = false)
    else members
  }

  private def convertMember(stat: Stat, static: Boolean): Seq[Node] = stat match {
    case d: Defn.Def => Seq(convertMethod(d, static))
    case d: Decl.Def =>
      Seq(method(d.name.value, d.paramss.flatten.map(convertParameter), d.tparams, Some(convertType(d.decltpe)),
                 block(Seq.empty), d.mods, static, abstr = true))
    case v: Defn.Val =>
      v.pats.collect { case Pat.Var(n) =>
        field(n.value, v.decltpe, Some(convertExpr(v.rhs)), v.mods, static, immutable = true) }
    case v: Defn.Var =>
      v.pats.collect { case Pat.Var(n) =>
        field(n.value, v.decltpe, v.rhs.map(convertExpr), v.mods, static, immutable = false) }
    case v: Decl.Val =>
      v.pats.collect { case Pat.Var(n) => field(n.value, Some(v.decltpe), None, v.mods, static, immutable = true) }
    case v: Decl.Var =>
      v.pats.collect { case Pat.Var(n) => field(n.value, Some(v.decltpe), None, v.mods, static, immutable = false) }
    case c: Defn.Class => Seq(convertClass(c, None))
    case t: Defn.Trait if enumMembers.contains(t.name.value) => Seq(convertEnum(t))
    case t: Defn.Trait => Seq(convertTrait(t))
    case o: Defn.Object if isEnumMember(o) => Seq.empty
    case o: Defn.Object => Seq(convertObject(o))
    case t: Defn.Type => Seq(convertTypeAlias(t))
    case imp: Import => convertImport(imp)
    case other => Seq(unknown(other))
  }

  private def method(name: String, params: Seq[Node], tparams: Seq[Type.Param], retType: Option[Node],
                     body: Node, mods: Seq[Mod], static: Boolean, abstr: Boolean): Node =
    node("xnkMethodDecl",
      "receiver" -> None,
      "methodName" -> name,
      "mparams" -> params,
      "mreturnType" -> retType,
      "mbody" -> body,
      "methodGenericParams" -> genericParams(tparams),
      "methodIsAsync" -> false,
      "methodIsStatic" -> static,
      "methodIsAbstract" -> abstr,
      "methodIsFinal" -> mods.exists(_.is[Mod.Final]),
      "methodIsPrivate" -> isPrivate(mods),
      "methodIsProtected" -> isProtected(mods),
      "methodIsPublic" -> isPublic(mods))

  /** The parameters a call passes: an implicit parameter list is not one. */
  private def explicitParams(paramss: Seq[Seq[Term.Param]]): Seq[Node] =
    paramss.filterNot(_.exists(_.mods.exists(_.is[Mod.Implicit]))).flatten.map(convertParameter)

  private def convertMethod(d: Defn.Def, static: Boolean): Node = {
    incrementStat("MethodDecl")
    if (d.body.syntax == "???")
      method(d.name.value, explicitParams(d.paramss), d.tparams, d.decltpe.map(convertType),
             block(Seq.empty), d.mods, static, abstr = true)
    else
      method(d.name.value, explicitParams(d.paramss), d.tparams, d.decltpe.map(convertType),
             defBody(d.decltpe, d.body), d.mods, static, abstr = false)
  }

  private def convertFunc(d: Defn.Def): Node = {
    incrementStat("FuncDecl")
    node("xnkFuncDecl",
      "funcName" -> d.name.value,
      "params" -> explicitParams(d.paramss),
      "returnType" -> d.decltpe.map(convertType),
      "body" -> defBody(d.decltpe, d.body),
      "isAsync" -> false,
      "funcIsStatic" -> false,
      "funcVisibility" -> (if (isPrivate(d.mods)) "private" else "public"),
      "funcGenericParams" -> genericParams(d.tparams))
  }

  /** A def's body: its value, unless it returns Unit, is the `return`. */
  private def defBody(decltpe: Option[Type], body: Term): Node = {
    val returns = decltpe match {
      case Some(Type.Name("Unit")) => false
      case _ => true
    }
    block(stmtsValue(statsOf(body), if (returns) Some((v: Node) => ret(Some(v))) else None))
  }

  private def convertTypeAlias(t: Defn.Type): Node = {
    incrementStat("TypeAlias")
    node("xnkTypeAlias", "aliasName" -> t.name.value, "aliasGenericParams" -> genericParams(t.tparams),
         "aliasTarget" -> convertType(t.body))
  }

  private def convertParameter(p: Term.Param): Node =
    node("xnkParameter",
      "paramName" -> p.name.value,
      "paramType" -> p.decltpe.map(convertType),
      "defaultValue" -> p.default.map(convertExpr))

  private def convertType(tpe: Type): Node = tpe match {
    case Type.Name(value) => namedType(value)
    case Type.Select(qual, name) => namedType(s"${qual.syntax}.${name.value}")
    case Type.Apply(t, args) =>
      node("xnkGenericType", "genericTypeName" -> t.syntax, "genericBase" -> None,
           "genericArgs" -> args.map(convertType))
    case Type.Function(params, res) =>
      node("xnkFuncType", "funcParams" -> params.map(convertType), "funcReturnType" -> Some(convertType(res)))
    case Type.Tuple(args) =>
      node("xnkTupleType", "tupleTypeElements" -> args.map(a => node("xnkParameter",
        "paramName" -> "", "paramType" -> Some(convertType(a)), "defaultValue" -> None)))
    case Type.ByName(t) =>
      node("xnkFuncType", "funcParams" -> Seq.empty[Node], "funcReturnType" -> Some(convertType(t)))
    case Type.Repeated(t) => node("xnkArrayType", "elementType" -> convertType(t), "arraySize" -> None)
    case Type.Annotate(t, _) => convertType(t)
    case _ => namedType(tpe.syntax)
  }

  // ===========================================================================
  // Statements. A block's value (its last expression) is handed to a sink: a
  // `return` in a def returning a value, an assignment for `val x = { ... }`.
  // An `if`, `match`, `try` or block passes the sink on into its branches, so
  // no branch needs to be an expression (the Rust front end does the same).
  // ===========================================================================

  private def statsOf(t: Term): Seq[Stat] = t match {
    case Term.Block(stats) => stats
    case Lit.Unit() => Seq.empty
    case other => Seq(other)
  }

  private def stmtsValue(stats: Seq[Stat], sink: Option[Sink]): Seq[Node] =
    stats.zipWithIndex.flatMap { case (s, i) =>
      (s, sink) match {
        case (t: Term, Some(k)) if i == stats.length - 1 => valueStmts(t, k)
        case _ => convertStat(s)
      }
    }

  private val assignOps = Set("+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", ">>>=")

  /** A term that is done for its effect: it has no value to hand on. */
  private def isEffect(t: Term): Boolean = t match {
    case _: Term.Assign | _: Term.While | _: Term.Do | _: Term.For | _: Term.Return | _: Term.Throw => true
    case Lit.Unit() => true
    case Term.ApplyInfix(_, op, _, _) => assignOps.contains(op.value)
    case Term.If(_, _, Lit.Unit()) => true
    case Term.Apply(Term.Name("println" | "print"), _) => true
    case _ => false
  }

  private def valueStmts(t: Term, sink: Sink): Seq[Node] = t match {
    case Term.If(c, thenp, elsep) if !elsep.is[Lit.Unit] =>
      Seq(ifStmt(convertExpr(c), block(stmtsValue(statsOf(thenp), Some(sink))),
                 Some(block(stmtsValue(statsOf(elsep), Some(sink))))))
    case Term.Match(subj, cases) => Seq(matchStmt(subj, cases, Some(sink)))
    case Term.Block(stats) => Seq(block(stmtsValue(stats, Some(sink))))
    case tr: Term.Try => Seq(tryStmt(tr, Some(sink)))
    case _ if isEffect(t) => convertStat(t)
    case _ => Seq(sink(convertExpr(t)))
  }

  private def convertStat(stat: Stat): Seq[Node] = stat match {
    case Term.If(c, thenp, elsep) =>
      incrementStat("IfStmt")
      val els = if (elsep.is[Lit.Unit]) None else Some(block(statsOf(elsep).flatMap(convertStat)))
      Seq(ifStmt(convertExpr(c), block(statsOf(thenp).flatMap(convertStat)), els))
    case Term.Match(subj, cases) => Seq(matchStmt(subj, cases, None))
    case Term.Block(stats) => Seq(block(stats.flatMap(convertStat)))
    case Term.While(c, body) =>
      incrementStat("WhileStmt")
      Seq(node("xnkWhileStmt", "whileCondition" -> convertExpr(c),
               "whileBody" -> block(statsOf(body).flatMap(convertStat))))
    case Term.Do(body, c) =>
      incrementStat("DoWhileStmt")
      Seq(node("xnkDoWhileStmt", "whileCondition" -> convertExpr(c),
               "whileBody" -> block(statsOf(body).flatMap(convertStat))))
    case Term.For(enums, body) =>
      incrementStat("ForStmt")
      lowerFor(enums, body)
    case tr: Term.Try => Seq(tryStmt(tr, None))
    case Term.Return(e) =>
      incrementStat("ReturnStmt")
      Seq(ret(if (e.is[Lit.Unit]) None else Some(convertExpr(e))))
    case Term.Throw(e) =>
      incrementStat("ThrowStmt")
      Seq(node("xnkThrowStmt", "throwExpr" -> convertExpr(e)))
    case v: Defn.Val => convertLocalVal(v.pats, v.decltpe, Some(v.rhs), mutable = false)
    case v: Defn.Var => convertLocalVal(v.pats, v.decltpe, v.rhs, mutable = true)
    case d: Defn.Def => Seq(convertFunc(d))
    case c: Defn.Class => Seq(convertClass(c, None))
    case t: Defn.Trait => Seq(convertTrait(t))
    case o: Defn.Object => Seq(convertObject(o))
    case imp: Import => Seq.empty   // a local import names nothing XLang keeps
    case t: Term => Seq(convertExpr(t))
    case other => Seq(unknown(other))
  }

  /** An `if`, `match`, `try` or multi-statement block that cannot be a
   *  single expression. */
  private def needsStatements(t: Term): Boolean = t match {
    case Term.If(_, a, b) => !b.is[Lit.Unit] && (!isSimple(a) || !isSimple(b))
    case _: Term.Match | _: Term.Try => true
    case Term.Block(stats) => stats.length != 1 || !stats.head.is[Term] || needsStatements(stats.head.asInstanceOf[Term])
    case _ => false
  }

  private def isSimple(t: Term): Boolean = t match {
    case Term.Block(Seq(s: Term)) => isSimple(s)
    case _: Term.Block | _: Term.Match | _: Term.Try | _: Term.While | _: Term.For | _: Term.Do => false
    case Term.If(_, a, b) => !b.is[Lit.Unit] && isSimple(a) && isSimple(b)
    case _ => true
  }

  /** `val x = e`, `var x = e`, `val (a, b) = e`. A value that needs
   *  statements is computed into the variable, declared first. */
  private def convertLocalVal(pats: Seq[Pat], decltpe: Option[Type], rhs: Option[Term],
                              mutable: Boolean): Seq[Node] = {
    incrementStat(if (mutable) "VarDecl" else "ValDecl")
    val kind = if (mutable) "xnkVarDecl" else "xnkLetDecl"
    pats.flatMap {
      case Pat.Var(n) =>
        rhs match {
          case Some(r) if needsStatements(r) =>
            Seq(node("xnkVarDecl", "declName" -> n.value, "declType" -> decltpe.map(convertType),
                     "initializer" -> None)) ++ valueStmts(r, v => asgn(ident(n.value), v))
          case _ =>
            Seq(node(kind, "declName" -> n.value, "declType" -> decltpe.map(convertType),
                     "initializer" -> rhs.map(convertExpr)))
        }
      case Pat.Tuple(args) if args.forall(a => a.is[Pat.Var] || a.is[Pat.Wildcard]) && rhs.isDefined =>
        Seq(node("xnkTupleUnpacking", "unpackTargets" -> args.map(patTarget),
                 "unpackExpr" -> convertExpr(rhs.get)))
      case p => Seq(unknown(p))
    }
  }

  private def tryStmt(tr: Term.Try, sink: Option[Sink]): Node = {
    incrementStat("TryStmt")
    val clauses = tr.catchp.map { cas =>
      val (catchType, catchVar) = cas.pat match {
        case Pat.Typed(Pat.Var(name), tpe) => (Some(convertType(tpe)), Some(name.value))
        case Pat.Typed(Pat.Wildcard(), tpe) => (Some(convertType(tpe)), None)
        case Pat.Var(name) => (Some(namedType("Throwable")), Some(name.value))
        case _ => (Some(namedType("Throwable")), None)
      }
      node("xnkCatchStmt", "catchType" -> catchType, "catchVar" -> catchVar,
           "catchBody" -> block(stmtsValue(statsOf(cas.body), sink)))
    }
    node("xnkTryStmt",
      "tryBody" -> block(stmtsValue(statsOf(tr.expr), sink)),
      "catchClauses" -> clauses,
      "finallyClause" -> tr.finallyp.map(f => node("xnkFinallyStmt",
        "finallyBody" -> block(statsOf(f).flatMap(convertStat)))))
  }

  private def matchStmt(subj: Term, cases: Seq[Case], sink: Option[Sink]): Node = {
    incrementStat("MatchStmt")
    node("xnkMatchStmt",
      "matchSubject" -> convertExpr(subj),
      "matchArms" -> cases.map(c => node("xnkMatchArm",
        "armPattern" -> convertPattern(c.pat),
        "armGuard" -> c.cond.map(convertExpr),
        "armBody" -> block(stmtsValue(statsOf(c.body), sink)))))
  }

  // --- for --------------------------------------------------------------------

  /** A for loop's target: a name, or a tuple of names. */
  private def patTarget(p: Pat): Node = p match {
    case Pat.Var(n) => ident(n.value)
    case Pat.Wildcard() => ident("_")
    case Pat.Tuple(args) => node("xnkTupleExpr", "elements" -> args.map(patTarget))
    case Pat.Typed(inner, _) => patTarget(inner)
    case other => unknown(other)
  }

  /** `for (x <- xs if p; y = f(x)) body`: nested loops, an `if` per guard. */
  private def lowerFor(enums: Seq[Enumerator], body: Term): Seq[Node] = enums.toList match {
    case Nil => statsOf(body).flatMap(convertStat)
    case Enumerator.Generator(pat, rhs) :: rest => Seq(foreach(pat, rhs, rest, body))
    case Enumerator.CaseGenerator(pat, rhs) :: rest => Seq(foreach(pat, rhs, rest, body))
    case Enumerator.Guard(c) :: rest => Seq(ifStmt(convertExpr(c), block(lowerFor(rest, body)), None))
    case Enumerator.Val(pat, rhs) :: rest =>
      convertLocalVal(Seq(pat), None, Some(rhs), mutable = false) ++ lowerFor(rest, body)
    case other :: _ => Seq(unknown(other))
  }

  private def foreach(pat: Pat, rhs: Term, rest: List[Enumerator], body: Term): Node =
    node("xnkForeachStmt", "foreachVar" -> patTarget(pat), "foreachIter" -> convertExpr(rhs),
         "foreachBody" -> block(lowerFor(rest, body)))

  /** `for (x <- xs if p) yield e`: a comprehension. */
  private def forYield(t: Term.ForYield): Node = {
    incrementStat("ForYield")
    val fors = mutable.ArrayBuffer[Node]()
    val conds = mutable.ArrayBuffer[Node]()
    for (e <- t.enums) e match {
      case Enumerator.Generator(pat, rhs) => fors += compFor(pat, rhs)
      case Enumerator.CaseGenerator(pat, rhs) => fors += compFor(pat, rhs)
      case Enumerator.Guard(c) => conds += convertExpr(c)
      case other => return unknown(t)   // a `x = e` binding has no place in one
    }
    node("xnkExternal_Comprehension", "extCompExpr" -> convertExpr(t.body),
         "extCompFors" -> fors.toSeq, "extCompIf" -> conds.toSeq)
  }

  private def compFor(pat: Pat, rhs: Term): Node = {
    val vars = pat match {
      case Pat.Tuple(args) => args.map(patTarget)
      case p => Seq(patTarget(p))
    }
    node("xnkCompFor", "vars" -> vars, "iter" -> convertExpr(rhs))
  }

  // ===========================================================================
  // Expressions
  // ===========================================================================

  private def convertExpr(term: Term): Node = term match {
    case Term.Apply(fun, args) => convertApply(fun, args.toSeq)
    case Term.ApplyType(fun, _) => convertExpr(fun)
    case Term.ApplyInfix(lhs, op, _, args) => convertInfix(lhs, op.value, args.toSeq)
    case Term.ApplyUnary(op, arg) =>
      incrementStat("UnaryExpr")
      node("xnkUnaryExpr", "unaryOp" -> unaryOpMap.getOrElse(op.value, op.value),
           "unaryOperand" -> convertExpr(arg))
    case Term.Assign(lhs, rhs) =>
      incrementStat("Assign")
      asgn(convertExpr(lhs), convertExpr(rhs))
    case Term.If(c, thenp, elsep) if !elsep.is[Lit.Unit] && isSimple(thenp) && isSimple(elsep) =>
      incrementStat("Ternary")
      node("xnkExternal_Ternary", "extTernaryCondition" -> convertExpr(c),
           "extTernaryThen" -> convertExpr(single(thenp)), "extTernaryElse" -> convertExpr(single(elsep)))
    case Term.Block(Seq(s: Term)) => convertExpr(s)
    case _: Term.If | _: Term.Block | _: Term.While | _: Term.Do | _: Term.For | _: Term.Try |
         _: Term.Return | _: Term.Throw =>
      // a statement where a value is read: its statements as a block
      val ss = convertStat(term)
      if (ss.length == 1) ss.head else block(ss)
    case Term.Match(subj, cases) => matchStmt(subj, cases, None)
    case t: Term.ForYield => forYield(t)
    case Term.Function(params, body) => lambda(params.map(convertParameter), body)
    case Term.AnonymousFunction(body) =>
      incrementStat("AnonymousFunction")
      placeholders.push(mutable.ArrayBuffer[String]())
      val b = convertExpr(body)
      val names = placeholders.pop()
      node("xnkLambdaExpr", "lambdaParams" -> names.toSeq.map(n => node("xnkParameter",
        "paramName" -> n, "paramType" -> None, "defaultValue" -> None)),
        "lambdaReturnType" -> None, "lambdaBody" -> b)
    case Term.Placeholder() if placeholders.nonEmpty =>
      tempCount += 1
      val n = s"x$$$tempCount"
      placeholders.top += n
      ident(n)
    case Term.PartialFunction(cases) =>
      incrementStat("PartialFunction")
      tempCount += 1
      val x = s"x$$$tempCount"
      node("xnkLambdaExpr", "lambdaParams" -> Seq(node("xnkParameter", "paramName" -> x,
          "paramType" -> None, "defaultValue" -> None)),
        "lambdaReturnType" -> None,
        "lambdaBody" -> block(Seq(matchStmt(Term.Name(x), cases, Some((v: Node) => ret(Some(v)))))))
    case Term.Tuple(args) => node("xnkTupleExpr", "elements" -> args.map(convertExpr))
    case Term.Interpolate(prefix, parts, args) if prefix.value == "s" || prefix.value == "raw" =>
      incrementStat("Interpolation")
      val pieces = mutable.ArrayBuffer[Node]()
      val isExpr = mutable.ArrayBuffer[Boolean]()
      parts.zipWithIndex.foreach { case (p, i) =>
        val text = p match { case Lit.String(v) => v; case other => other.syntax }
        val decoded = if (prefix.value == "s") unescape(text) else text
        if (decoded.nonEmpty) { pieces += strLit(decoded); isExpr += false }
        if (i < args.length) { pieces += convertExpr(args(i)); isExpr += true }
      }
      node("xnkExternal_StringInterp", "extInterpParts" -> pieces.toSeq, "extInterpIsExpr" -> isExpr.toSeq)
    case Term.Ascribe(e, _) => convertExpr(e)
    case Term.Repeated(e) => convertExpr(e)
    case Term.Eta(e) => convertExpr(e)
    case Term.Select(qual, name) =>
      incrementStat("MemberAccessExpr")
      // a tuple's `_1` is its first element, named by index as XLang names them
      val m = if (name.value.matches("_[1-9][0-9]*")) (name.value.drop(1).toInt - 1).toString else name.value
      member(convertExpr(qual), m)
    case Term.New(init) =>
      incrementStat("NewExpr")
      call(convertType(init.tpe), init.argss.flatten.map(convertExpr), ctor = true)
    case Term.This(_) => node("xnkThisExpr")
    case Term.Super(_, _) => node("xnkBaseExpr")
    case Term.Name(value) =>
      incrementStat("Identifier")
      enumOf.get(value) match {
        case Some(e) => member(ident(e), value)   // a case object of an enum
        case None => ident(value)
      }
    case Lit.Int(v) => intLit(v.toString)
    case Lit.Long(v) => intLit(v.toString)
    case Lit.Double(v) => node("xnkFloatLit", "literalValue" -> v.toString)
    case Lit.Float(v) => node("xnkFloatLit", "literalValue" -> v.toString)
    case Lit.String(v) => strLit(v)
    case Lit.Char(v) => node("xnkCharLit", "literalValue" -> v.toString)
    case Lit.Boolean(v) => node("xnkBoolLit", "boolValue" -> v)
    case Lit.Null() => node("xnkNilLit")
    case Lit.Unit() => block(Seq.empty)
    case other => unknown(other)
  }

  private def single(t: Term): Term = t match {
    case Term.Block(Seq(s: Term)) => single(s)
    case other => other
  }

  /** A lambda: an expression body as it is, statements with their last
   *  value returned. */
  private def lambda(params: Seq[Node], body: Term): Node = {
    incrementStat("LambdaExpr")
    val b = if (isSimple(body)) convertExpr(single(body))
            else block(stmtsValue(statsOf(body), Some((v: Node) => ret(Some(v)))))
    node("xnkLambdaExpr", "lambdaParams" -> params, "lambdaReturnType" -> None, "lambdaBody" -> b)
  }

  /** `f(a, b)`; `Rect(1, 2)` constructs a case class; `f(x = 1)` names its
   *  argument. */
  private def convertApply(fun: Term, args: Seq[Term]): Node = {
    incrementStat("CallExpr")
    val as = args.map {
      case Term.Assign(Term.Name(n), v) =>
        node("xnkArgument", "argName" -> Some(n), "argValue" -> convertExpr(v))
      case a => convertExpr(a)
    }
    fun match {
      case Term.Name(n) if classNames.contains(n) => call(namedType(n), as, ctor = true)
      case Term.ApplyType(Term.Name(n), targs) if classNames.contains(n) =>
        call(node("xnkGenericType", "genericTypeName" -> n, "genericBase" -> None,
                  "genericArgs" -> targs.map(convertType)), as, ctor = true)
      case _ => call(convertExpr(fun), as)
    }
  }

  /** `a op b`: an operator, a range (`1 to n`, `0 until n`), a pair
   *  (`k -> v`), or a method of `a` (of `b`, for an operator ending in `:`). */
  private def convertInfix(lhs: Term, op: String, args: Seq[Term]): Node = {
    incrementStat("InfixExpr")
    def rhs: Node = if (args.length == 1) convertExpr(args.head) else node("xnkTupleExpr", "elements" -> args.map(convertExpr))
    op match {
      case "to" if args.length == 1 => binary("range", convertExpr(lhs), rhs)
      case "until" if args.length == 1 => binary("range", convertExpr(lhs), binary("sub", rhs, intLit("1")))
      case "->" if args.length == 1 => node("xnkTupleExpr", "elements" -> Seq(convertExpr(lhs), rhs))
      case _ if binaryOpMap.contains(op) && args.length == 1 => binary(binaryOpMap(op), convertExpr(lhs), rhs)
      case _ if op.endsWith(":") && args.length == 1 => call(member(rhs, op), Seq(convertExpr(lhs)))
      case _ => call(member(convertExpr(lhs), op), args.map(convertExpr))
    }
  }

  private def unescape(s: String): String = {
    val b = new StringBuilder
    var i = 0
    while (i < s.length) {
      if (s(i) == '\\' && i + 1 < s.length) {
        s(i + 1) match {
          case 'n' => b += '\n'; case 't' => b += '\t'; case 'r' => b += '\r'
          case '"' => b += '"'; case '\\' => b += '\\'; case '\'' => b += '\''
          case c => b += '\\'; b += c
        }
        i += 2
      } else { b += s(i); i += 1 }
    }
    b.toString
  }

  // ===========================================================================
  // Patterns
  // ===========================================================================

  private def wildcard: Node = node("xnkWildcardPattern")

  /** A type test: the class (with any fields), as `case r: Rect` reads. */
  private def typePattern(tpe: Type): Node =
    node("xnkVariantPattern", "patTypeName" -> "", "patVariantName" -> tpe.syntax.takeWhile(_ != '['),
         "patPositional" -> Seq.empty[Node], "patNamed" -> Seq.empty[Node], "patHasRest" -> true)

  private def variantPattern(path: String, subs: Seq[Node]): Node = {
    val (typeName, name) = path.lastIndexOf('.') match {
      case -1 => (enumOf.getOrElse(path, ""), path)
      case i => (path.take(i), path.drop(i + 1))
    }
    node("xnkVariantPattern", "patTypeName" -> typeName, "patVariantName" -> name,
         "patPositional" -> subs, "patNamed" -> Seq.empty[Node], "patHasRest" -> false)
  }

  private def convertPattern(pat: Pat): Node = pat match {
    case Pat.Var(name) => node("xnkBindingPattern", "bindName" -> name.value, "bindSubpattern" -> None)
    case Pat.Wildcard() => wildcard
    case Pat.SeqWildcard() => wildcard
    case Pat.Bind(Pat.Var(name), rhs) =>
      node("xnkBindingPattern", "bindName" -> name.value, "bindSubpattern" -> Some(convertPattern(rhs)))
    case Pat.Typed(Pat.Var(name), tpe) =>
      node("xnkBindingPattern", "bindName" -> name.value, "bindSubpattern" -> Some(typePattern(tpe)))
    case Pat.Typed(Pat.Wildcard(), tpe) => typePattern(tpe)
    case Pat.Alternative(a, b) =>
      def alts(p: Pat): Seq[Node] = p match {
        case Pat.Alternative(x, y) => alts(x) ++ alts(y)
        case other => Seq(convertPattern(other))
      }
      node("xnkOrPattern", "orAlternatives" -> (alts(a) ++ alts(b)))
    case Pat.Tuple(args) => node("xnkTuplePattern", "tuplePatElements" -> args.map(convertPattern))
    case Pat.Extract(fun, args) => variantPattern(fun.syntax, args.map(convertPattern))
    case Pat.ExtractInfix(lhs, op, rhs) =>
      variantPattern(op.value, (lhs +: rhs).map(convertPattern))
    case Term.Name(n) => variantPattern(n, Seq.empty)   // a stable identifier: `case Red`, `case None`
    case s: Term.Select => variantPattern(s.syntax, Seq.empty)
    case l: Lit => convertExpr(l)
    case other => unknown(other)
  }
}
