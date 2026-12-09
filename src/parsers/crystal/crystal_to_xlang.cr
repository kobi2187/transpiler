# Crystal to XLang: reads a Crystal file with the Crystal compiler's own
# parser (`compiler/crystal/syntax`) and writes the XLang JSON that
# src/core/xlangtypes.nim defines, each kind's fields as named there and
# each operator as the schema spells it (`add`, `lt`).
#
# How Crystal's constructs are written in XLang:
# - A method's last expression is its value: the `return` of a def that has
#   one (an annotated non-Nil type, or none annotated and a last expression
#   that is not an effect), pushed into the branches of a final `if`,
#   `case` or `begin`. An `if` of two plain values is a ternary; a value
#   that needs statements is assigned in each branch.
# - A local is declared by its first assignment.
# - Operators are method calls in Crystal; here they are operators: `/` is
#   true division, `//` and `%` floor (`-7 // 2` is -4, `-7 % 3` is 2).
# - `@x` is a field; `def initialize(@x : T)` assigns it (the parser writes
#   that); `property`, `getter` and `setter` declare one. `Foo.new(a)`
#   constructs. `def self.f` is a class method. A call with no arguments and
#   no parentheses (`c.n`, `xs.size`) is a member read, which a target
#   resolves to a field or a method.
# - The iteration blocks are loops: `xs.each do |x|`, `xs.each_with_index
#   do |x, i|` (by index), `n.times do |i|`, `a.upto(b) do |i|`, `loop do`.
#   Any other block is a lambda argument.
# - `0..n` is the inclusive range, `0...n` the range to n - 1. `Int32?` is
#   an Option. `Color::Red` is the enum's member. `puts a, b` prints each on
#   its own line.
# - Top-level statements are the program's main.
#
# Usage: crystal_to_xlang <input.cr>   (XLang JSON on stdout)

require "compiler/crystal/syntax"
require "json"

alias J = String   # one serialized JSON value

module X
  def self.str(s : String) : J
    s.to_json
  end

  def self.bool(b : Bool) : J
    b.to_s
  end

  def self.arr(xs : Array(J)) : J
    "[" + xs.join(",") + "]"
  end

  def self.null : J
    "null"
  end

  def self.node(kind : String, **fields) : J
    parts = ["\"kind\":" + kind.to_json]
    fields.each { |k, v| parts << k.to_s.to_json + ":" + v }
    "{" + parts.join(",") + "}"
  end

  def self.ident(n : String) : J
    node("xnkIdentifier", identName: str(n))
  end

  def self.named(n : String) : J
    node("xnkNamedType", typeName: str(n))
  end

  def self.block(stmts : Array(J)) : J
    node("xnkBlockStmt", blockBody: arr(stmts))
  end

  def self.ret(v : J?) : J
    node("xnkReturnStmt", returnExpr: v || null)
  end

  def self.asgn(l : J, r : J) : J
    node("xnkAsgn", asgnLeft: l, asgnRight: r)
  end

  def self.member(e : J, n : String) : J
    node("xnkMemberAccessExpr", memberExpr: e, memberName: str(n))
  end

  def self.call(callee : J, args : Array(J), ctor = false) : J
    node("xnkCallExpr", callee: callee, args: arr(args), isConstructor: bool(ctor))
  end

  def self.binary(op : String, l : J, r : J) : J
    node("xnkBinaryExpr", binaryOp: str(op), binaryLeft: l, binaryRight: r)
  end

  def self.int(v : String) : J
    node("xnkIntLit", literalValue: str(v))
  end

  def self.if_stmt(c : J, body : J, els : J?) : J
    node("xnkIfStmt", ifCondition: c, ifBody: body, elifBranches: arr([] of J), elseBody: els || null)
  end
end

BIN_OPS = {"+" => "add", "-" => "sub", "*" => "mul", "/" => "div", "//" => "intdiv",
           "%" => "mod", "**" => "pow", "==" => "eq", "!=" => "neq", "<" => "lt",
           "<=" => "le", ">" => "gt", ">=" => "ge", "&" => "bitand", "|" => "bitor",
           "^" => "bitxor", "<<" => "shl", ">>" => "shr", "<=>" => "spaceship"}
OP_ASSIGN = {"+" => "adda", "-" => "suba", "*" => "mula", "/" => "diva", "%" => "moda",
             "&" => "bitanda", "|" => "bitora", "^" => "bitxora", "<<" => "shla", ">>" => "shra",
             "**" => "powa", "||" => "nullcoalescea"}
LOOP_BLOCKS = ["each", "each_with_index", "times", "upto", "each_index"]
EFFECT_CALLS = ["puts", "print", "p", "pp", "raise", "exit"]

class Converter
  @temp = 0
  @locals = [Set(String).new]
  @in_init = false
  @method_name = ""
  @method_params = [] of String

  def fresh(base : String) : String
    @temp += 1
    "#{base}#{@temp}"
  end

  # ===========================================================================
  # Types
  # ===========================================================================

  def type_of(t : Crystal::ASTNode?) : J
    case t
    when Nil then X.null
    when Crystal::Path then X.named(t.names.last)
    when Crystal::Generic
      base = t.name.is_a?(Crystal::Path) ? t.name.as(Crystal::Path).names.last : t.name.to_s
      args = t.type_vars.map { |a| type_of(a) }
      if base == "Hash" && args.size == 2
        X.node("xnkMapType", keyType: args[0], valueType: args[1])
      elsif base == "Tuple"
        X.node("xnkTupleType", tupleTypeElements: X.arr(args.map { |a|
          X.node("xnkParameter", paramName: X.str(""), paramType: a, defaultValue: X.null) }))
      else
        X.node("xnkGenericType", genericTypeName: X.str(base), genericBase: X.null, genericArgs: X.arr(args))
      end
    when Crystal::Union
      real = t.types.reject { |x| x.is_a?(Crystal::Path) && x.names.last == "Nil" }
      if real.size == 1 && real.size < t.types.size
        X.node("xnkGenericType", genericTypeName: X.str("Option"), genericBase: X.null,
               genericArgs: X.arr([type_of(real[0])]))
      elsif real.size == 1
        type_of(real[0])
      else
        X.named("Any")
      end
    else X.named(t.to_s)
    end
  end

  # ===========================================================================
  # Files and declarations
  # ===========================================================================

  def stmts_of(n : Crystal::ASTNode) : Array(Crystal::ASTNode)
    case n
    when Crystal::Expressions then n.expressions
    when Crystal::Nop then [] of Crystal::ASTNode
    else [n.as(Crystal::ASTNode)]
    end
  end

  def convert_file(src : String, file : String) : J
    ast = Crystal::Parser.parse(src)
    decls = [] of J
    main = [] of J
    stmts_of(ast).each do |s|
      case s
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::Alias
        decls.concat declaration(s)
      when Crystal::Def
        decls << func(s)
      when Crystal::Require
        decls << X.node("xnkImport", importPath: X.str(s.string))
      else
        main.concat stmt(s)
      end
    end
    # `main` beside the file's own `def main` is only its entry
    has_main = stmts_of(ast).any? { |s| s.is_a?(Crystal::Def) && s.name == "main" }
    only_main = main.size == 1 && has_main &&
                stmts_of(ast).count { |s| !s.is_a?(Crystal::Def | Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef | Crystal::Alias | Crystal::Require) } == 1 &&
                stmts_of(ast).any? { |s| s.is_a?(Crystal::Call) && s.name == "main" && s.obj.nil? && s.args.empty? }
    if main.size > 0 && !only_main
      decls << X.node("xnkFuncDecl", funcName: X.str(has_main ? "programMain" : "main"), params: X.arr([] of J),
                      returnType: X.named("void"), body: X.block(main), isAsync: X.bool(false),
                      funcIsStatic: X.bool(false), funcVisibility: X.str("public"),
                      funcGenericParams: X.arr([] of J))
    end
    X.node("xnkFile", fileName: X.str(File.basename(file)), sourceLang: X.str("crystal"),
           moduleDecls: X.arr(decls))
  end

  def declaration(s : Crystal::ASTNode) : Array(J)
    case s
    when Crystal::ClassDef then [class_decl(s)]
    when Crystal::ModuleDef
      inner = [] of J
      stmts_of(s.body).each do |x|
        case x
        when Crystal::Def then inner << method(x, static: true)
        when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::Alias
          inner.concat declaration(x)
        end
      end
      [X.node("xnkNamespace", namespaceName: X.str(s.name.names.join(".")), namespaceBody: X.arr(inner))]
    when Crystal::EnumDef
      members = s.members.compact_map do |m|
        if m.is_a?(Crystal::Arg)
          X.node("xnkEnumMember", enumMemberName: X.str(m.name),
                 enumMemberValue: m.default_value ? expr(m.default_value.not_nil!) : X.null,
                 enumMemberArgs: X.arr([] of J))
        end
      end
      [X.node("xnkEnumDecl", enumName: X.str(s.name.names.last), enumMembers: X.arr(members),
              enumBody: X.arr([] of J), enumIsPrivate: X.bool(false), enumIsProtected: X.bool(false),
              enumIsPublic: X.bool(true))]
    when Crystal::Alias
      [X.node("xnkTypeAlias", aliasName: X.str(s.name.names.last), aliasGenericParams: X.arr([] of J),
              aliasTarget: type_of(s.value))]
    else [] of J
    end
  end

  def field(name : String, type : J, init : J?, static = false) : J
    X.node("xnkFieldDecl", fieldName: X.str(name), fieldType: type, fieldInitializer: init || X.null,
           fieldIsStatic: X.bool(static), fieldIsFinal: X.bool(false), fieldIsVolatile: X.bool(false),
           fieldIsTransient: X.bool(false), fieldIsPrivate: X.bool(false), fieldIsProtected: X.bool(false),
           fieldIsPublic: X.bool(true))
  end

  # A class's fields: `@x : T` and `property x : T` declarations, and every
  # `@x` its `initialize` assigns, typed by the parameter or literal it takes.
  def class_decl(c : Crystal::ClassDef) : J
    members = [] of J
    fields = {} of String => J
    body = stmts_of(c.body)
    body.each do |s|
      case s
      when Crystal::TypeDeclaration
        if (v = s.var).is_a?(Crystal::InstanceVar)
          fields[v.name.lchop("@")] = type_of(s.declared_type)
        end
      when Crystal::Call
        if ["property", "getter", "setter"].includes?(s.name) && s.obj.nil?
          s.args.each do |a|
            if a.is_a?(Crystal::TypeDeclaration) && (v = a.var).is_a?(Crystal::Var)
              fields[v.name] = type_of(a.declared_type)
            end
          end
        end
      when Crystal::Def
        if s.name == "initialize"
          arg_types = {} of String => J
          s.args.each { |a| arg_types[a.name] = a.restriction ? type_of(a.restriction) : X.named("Any") }
          s.body.accept(IvarFinder.new(fields, arg_types))
        end
      end
    end
    fields.each { |n, t| members << field(n, t, nil) }
    body.each do |s|
      case s
      when Crystal::Def
        if s.name == "initialize"
          members << constructor(s)
        else
          members << method(s, static: !s.receiver.nil?)
        end
      when Crystal::ClassDef, Crystal::EnumDef
        members.concat declaration(s)
      end
    end
    bases = c.superclass ? [type_of(c.superclass)] : [] of J
    X.node("xnkClassDecl", typeNameDecl: X.str(c.name.names.last), baseTypes: X.arr(bases),
           members: X.arr(members), typeIsStatic: X.bool(false), typeIsFinal: X.bool(false),
           typeIsAbstract: X.bool(c.abstract?), typeIsPrivate: X.bool(false), typeIsProtected: X.bool(false),
           typeIsPublic: X.bool(true))
  end

  def params(d : Crystal::Def) : Array(J)
    d.args.map do |a|
      X.node("xnkParameter", paramName: X.str(a.name), paramType: a.restriction ? type_of(a.restriction) : X.null,
             defaultValue: a.default_value ? expr(a.default_value.not_nil!) : X.null)
    end
  end

  def with_scope(names : Array(String), &)
    @locals.push(Set(String).new(names))
    r = yield
    @locals.pop
    r
  end

  # A def's body: its last expression is the value, unless it returns Nil.
  def def_body(d : Crystal::Def) : J
    rt = d.return_type
    returns_nil = rt.is_a?(Crystal::Path) && rt.names.last == "Nil"
    @in_init = d.name == "initialize"
    @method_name = d.name
    @method_params = d.args.map(&.name)
    with_scope(d.args.map(&.name)) do
      if returns_nil || d.name == "initialize"
        X.block(stmts_of(d.body).flat_map { |s| stmt(s) })
      else
        sink = ->(v : J) { X.ret(v) }
        X.block(stmts_value(d.body, sink, annotated: !rt.nil?))
      end
    end
  end

  def method(d : Crystal::Def, static = false) : J
    X.node("xnkMethodDecl", receiver: X.null, methodName: X.str(d.name), mparams: X.arr(params(d)),
           mreturnType: d.return_type ? type_of(d.return_type) : X.null, mbody: def_body(d),
           methodGenericParams: X.arr([] of J), methodIsAsync: X.bool(false), methodIsStatic: X.bool(static),
           methodIsAbstract: X.bool(d.abstract?), methodIsFinal: X.bool(false), methodIsPrivate: X.bool(false),
           methodIsProtected: X.bool(false), methodIsPublic: X.bool(true))
  end

  # `initialize`: a `super(...)` statement in it is its base call.
  def constructor(d : Crystal::Def) : J
    inits = [] of J
    stmts_of(d.body).each do |s|
      if s.is_a?(Crystal::Call) && s.name == "super" && s.obj.nil?
        inits << X.node("xnkBaseCall", arguments: X.arr(s.args.map { |a| expr(a) }))
      end
    end
    X.node("xnkConstructorDecl", constructorParams: X.arr(params(d)), constructorInitializers: X.arr(inits),
           constructorBody: def_body(d), constructorIsPrivate: X.bool(false),
           constructorIsProtected: X.bool(false), constructorIsPublic: X.bool(true))
  end

  def func(d : Crystal::Def) : J
    X.node("xnkFuncDecl", funcName: X.str(d.name), params: X.arr(params(d)),
           returnType: d.return_type ? type_of(d.return_type) : X.null, body: def_body(d),
           isAsync: X.bool(false), funcIsStatic: X.bool(false), funcVisibility: X.str("public"),
           funcGenericParams: X.arr([] of J))
  end

  # ===========================================================================
  # Statements; a block's value handed to a sink
  # ===========================================================================

  def effect?(n : Crystal::ASTNode) : Bool
    case n
    when Crystal::Assign, Crystal::OpAssign, Crystal::MultiAssign, Crystal::While, Crystal::Until,
         Crystal::Return, Crystal::Break, Crystal::Next, Crystal::Nop, Crystal::TypeDeclaration
      true
    when Crystal::Call
      (n.obj.nil? && EFFECT_CALLS.includes?(n.name)) || !n.block.nil? && LOOP_BLOCKS.includes?(n.name) ||
        n.name.ends_with?("=") && !BIN_OPS.has_key?(n.name) || n.name == "<<" && false
    when Crystal::If, Crystal::Unless
      n.else.is_a?(Crystal::Nop)
    else false
    end
  end

  def stmts_value(n : Crystal::ASTNode, sink : J -> J, annotated = true) : Array(J)
    ss = stmts_of(n)
    res = [] of J
    ss.each_with_index do |s, i|
      if i == ss.size - 1
        res.concat value_stmts(s, sink, annotated)
      else
        res.concat stmt(s)
      end
    end
    res
  end

  def value_stmts(n : Crystal::ASTNode, sink : J -> J, annotated = true) : Array(J)
    case n
    when Crystal::If
      return stmt(n) if n.else.is_a?(Crystal::Nop)
      [X.if_stmt(expr(n.cond), X.block(stmts_value(n.then, sink, annotated)),
                 X.block(stmts_value(n.else, sink, annotated)))]
    when Crystal::Unless
      return stmt(n) if n.else.is_a?(Crystal::Nop)
      [X.if_stmt(X.node("xnkUnaryExpr", unaryOp: X.str("not"), unaryOperand: expr(n.cond)),
                 X.block(stmts_value(n.then, sink, annotated)), X.block(stmts_value(n.else, sink, annotated)))]
    when Crystal::Case then [case_stmt(n, sink)]
    when Crystal::Expressions then stmts_value(n, sink, annotated)
    when Crystal::ExceptionHandler then [try_stmt(n, sink)]
    else
      effect?(n) ? stmt(n) : [sink.call(expr(n))]
    end
  end

  def declared?(name : String) : Bool
    @locals.any?(&.includes?(name))
  end

  def stmt(n : Crystal::ASTNode) : Array(J)
    case n
    when Crystal::Nop then [] of J
    when Crystal::Call
      if n.name == "super" && n.obj.nil? && @in_init
        return [] of J   # the constructor's base call
      end
      call_stmt(n)
    when Crystal::Expressions then n.expressions.flat_map { |s| stmt(s) }
    when Crystal::Assign then assign(n)
    when Crystal::OpAssign
      op = OP_ASSIGN[n.op]? || "adda"
      [X.binary(op, expr(n.target), expr(n.value))]
    when Crystal::MultiAssign
      [X.node("xnkTupleUnpacking", unpackTargets: X.arr(n.targets.map { |t| expr(t) }),
              unpackExpr: n.values.size == 1 ? expr(n.values[0]) : X.node("xnkTupleExpr",
                elements: X.arr(n.values.map { |v| expr(v) }), collectionType: X.null))]
    when Crystal::If
      els = n.else.is_a?(Crystal::Nop) ? nil : X.block(stmt(n.else))
      [X.if_stmt(expr(n.cond), X.block(stmt(n.then)), els)]
    when Crystal::Unless
      els = n.else.is_a?(Crystal::Nop) ? nil : X.block(stmt(n.else))
      [X.if_stmt(X.node("xnkUnaryExpr", unaryOp: X.str("not"), unaryOperand: expr(n.cond)),
                 X.block(stmt(n.then)), els)]
    when Crystal::While
      [X.node("xnkWhileStmt", whileCondition: expr(n.cond), whileBody: X.block(stmt(n.body)))]
    when Crystal::Until
      [X.node("xnkWhileStmt", whileCondition: X.node("xnkUnaryExpr", unaryOp: X.str("not"),
              unaryOperand: expr(n.cond)), whileBody: X.block(stmt(n.body)))]
    when Crystal::Case then [case_stmt(n, nil)]
    when Crystal::Return then [X.ret(n.exp ? expr(n.exp.not_nil!) : nil)]
    when Crystal::Break then [X.node("xnkBreakStmt", label: X.null)]
    when Crystal::Next then [X.node("xnkContinueStmt", label: X.null)]
    when Crystal::ExceptionHandler then [try_stmt(n, nil)]
    when Crystal::TypeDeclaration
      v = n.var
      if v.is_a?(Crystal::Var)
        @locals.last << v.name
        [X.node("xnkVarDecl", declName: X.str(v.name), declType: type_of(n.declared_type),
                initializer: n.value ? expr(n.value.not_nil!) : X.null)]
      else
        [] of J
      end
    when Crystal::Def then [func(n)]
    else [expr(n)]
    end
  end

  # `x = v`: the first assignment of a local declares it; a value that needs
  # statements is assigned in each branch.
  def assign(n : Crystal::Assign) : Array(J)
    t = n.target
    if t.is_a?(Crystal::Var) && !declared?(t.name)
      @locals.last << t.name
      if needs_statements?(n.value)
        res = [X.node("xnkVarDecl", declName: X.str(t.name), declType: X.null, initializer: X.null)]
        sink = ->(v : J) { X.asgn(X.ident(t.as(Crystal::Var).name), v) }
        return res + value_stmts(n.value, sink)
      end
      return [X.node("xnkVarDecl", declName: X.str(t.name), declType: X.null, initializer: expr(n.value))]
    end
    if needs_statements?(n.value)
      target = expr(t)
      sink = ->(v : J) { X.asgn(target, v) }
      return value_stmts(n.value, sink)
    end
    [X.asgn(expr(t), expr(n.value))]
  end

  def needs_statements?(n : Crystal::ASTNode) : Bool
    case n
    when Crystal::If then !n.else.is_a?(Crystal::Nop) && !(simple?(n.then) && simple?(n.else))
    when Crystal::Case, Crystal::ExceptionHandler then true
    when Crystal::Expressions then n.expressions.size != 1 || needs_statements?(n.expressions[0])
    else false
    end
  end

  def simple?(n : Crystal::ASTNode) : Bool
    case n
    when Crystal::Expressions then n.expressions.size == 1 && simple?(n.expressions[0])
    when Crystal::If then !n.else.is_a?(Crystal::Nop) && simple?(n.then) && simple?(n.else)
    when Crystal::Case, Crystal::While, Crystal::Until, Crystal::ExceptionHandler then false
    else true
    end
  end

  def single(n : Crystal::ASTNode) : Crystal::ASTNode
    n.is_a?(Crystal::Expressions) && n.expressions.size == 1 ? single(n.expressions[0]) : n
  end

  # `case x when a, b ... when 1..5 ... when Int32 ... else ...`: a match;
  # `case when cond ...` (no subject): an if chain.
  def case_stmt(n : Crystal::Case, sink : (J -> J)?) : J
    body = ->(b : Crystal::ASTNode) { sink ? X.block(stmts_value(b, sink.not_nil!)) : X.block(stmt(b)) }
    if n.cond.nil?
      acc = n.else ? body.call(n.else.not_nil!) : nil
      n.whens.reverse_each do |w|
        c = w.conds.map { |x| expr(x) }.reduce { |a, b| X.binary("or", a, b) }
        acc = X.if_stmt(c, body.call(w.body), acc)
      end
      return acc || X.block([] of J)
    end
    arms = n.whens.map do |w|
      alts = w.conds.map { |c| pattern(c) }
      pat = alts.size == 1 ? alts[0] : X.node("xnkOrPattern", orAlternatives: X.arr(alts))
      X.node("xnkMatchArm", armPattern: pat, armGuard: X.null, armBody: body.call(w.body))
    end
    if (e = n.else)
      arms << X.node("xnkMatchArm", armPattern: X.node("xnkWildcardPattern"), armGuard: X.null,
                     armBody: body.call(e))
    end
    X.node("xnkMatchStmt", matchSubject: expr(n.cond.not_nil!), matchArms: X.arr(arms))
  end

  def pattern(c : Crystal::ASTNode) : J
    case c
    when Crystal::RangeLiteral
      hi = c.exclusive? ? X.binary("sub", expr(c.to), X.int("1")) : expr(c.to)
      X.binary("range", expr(c.from), hi)
    when Crystal::Path
      # a type (`when Int32`), or an enum member (`when Color::Red`)
      if c.names.size > 1
        X.node("xnkVariantPattern", patTypeName: X.str(c.names[0..-2].join(".")),
               patVariantName: X.str(c.names.last), patPositional: X.arr([] of J),
               patNamed: X.arr([] of J), patHasRest: X.bool(false))
      else
        X.node("xnkVariantPattern", patTypeName: X.str(""), patVariantName: X.str(c.names.last),
               patPositional: X.arr([] of J), patNamed: X.arr([] of J), patHasRest: X.bool(true))
      end
    when Crystal::Underscore then X.node("xnkWildcardPattern")
    else expr(c)
    end
  end

  def try_stmt(n : Crystal::ExceptionHandler, sink : (J -> J)?) : J
    body = ->(b : Crystal::ASTNode) { sink ? X.block(stmts_value(b, sink.not_nil!)) : X.block(stmt(b)) }
    clauses = (n.rescues || [] of Crystal::Rescue).map do |r|
      t = r.types && !r.types.not_nil!.empty? ? type_of(r.types.not_nil![0]) : X.named("Exception")
      X.node("xnkCatchStmt", catchType: t, catchVar: r.name ? X.str(r.name.not_nil!) : X.null,
             catchBody: body.call(r.body))
    end
    fin = n.ensure ? X.node("xnkFinallyStmt", finallyBody: X.block(stmt(n.ensure.not_nil!))) : X.null
    X.node("xnkTryStmt", tryBody: body.call(n.body), catchClauses: X.arr(clauses), finallyClause: fin)
  end

  # A call as a statement: an iteration block is a loop; `puts a, b` prints
  # each on its own line.
  def call_stmt(n : Crystal::Call) : Array(J)
    if (obj = n.obj) && n.name == "[]=" && n.args.size == 2 && needs_statements?(n.args[1])
      # `h[k] = case ...`: the value assigned in each branch
      target = X.node("xnkIndexExpr", indexExpr: expr(obj), indexArgs: X.arr([expr(n.args[0])]))
      return value_stmts(n.args[1], ->(v : J) { X.asgn(target, v) })
    end
    if n.obj.nil? && n.name == "puts" && n.args.size > 1
      return n.args.map { |a| X.call(X.ident("puts"), [expr(a)]) }
    end
    if (b = n.block) && (loop = block_loop(n, b))
      return loop
    end
    [expr(n)]
  end

  def block_loop(n : Crystal::Call, b : Crystal::Block) : Array(J)?
    names = b.args.map(&.name)
    obj = n.obj
    body = ->{ with_scope(names) { X.block(stmt(b.body)) } }
    case n.name
    when "loop"
      return nil unless obj.nil?
      [X.node("xnkWhileStmt", whileCondition: X.node("xnkBoolLit", boolValue: X.bool(true)), whileBody: body.call)]
    when "each"
      return nil if obj.nil? || names.size != 1
      [foreach(X.ident(names[0]), iter_of(obj), body.call)]
    when "times"
      return nil if obj.nil? || names.size > 1
      v = names.size == 1 ? names[0] : fresh("i")
      [foreach(X.ident(v), X.binary("range", X.int("0"), X.binary("sub", expr(obj), X.int("1"))), body.call)]
    when "upto"
      return nil if obj.nil? || names.size != 1 || n.args.size != 1
      [foreach(X.ident(names[0]), X.binary("range", expr(obj), expr(n.args[0])), body.call)]
    when "each_index"
      return nil if obj.nil? || names.size != 1
      [foreach(X.ident(names[0]), X.binary("range", X.int("0"),
                 X.binary("sub", X.member(expr(obj), "size"), X.int("1"))), body.call)]
    when "each_with_index"
      # by index: `for i in 0 .. xs.size - 1`, the element read at i
      return nil if obj.nil? || names.size != 2
      res = [] of J
      src = expr(obj)
      unless obj.is_a?(Crystal::Var)
        tmp = fresh("items")
        res << X.node("xnkLetDecl", declName: X.str(tmp), declType: X.null, initializer: src)
        src = X.ident(tmp)
      end
      inner = with_scope(names) do
        el = X.node("xnkLetDecl", declName: X.str(names[0]), declType: X.null,
                    initializer: X.node("xnkIndexExpr", indexExpr: src, indexArgs: X.arr([X.ident(names[1])])))
        X.block([el] + stmt(b.body))
      end
      res << foreach(X.ident(names[1]), X.binary("range", X.int("0"),
               X.binary("sub", X.member(src, "size"), X.int("1"))), inner)
      res
    else nil
    end
  end

  def foreach(v : J, iter : J, body : J) : J
    X.node("xnkForeachStmt", foreachVar: v, foreachIter: iter, foreachBody: body)
  end

  # `(0...n).each`: the range; anything else as it is
  def iter_of(n : Crystal::ASTNode) : J
    expr(n)
  end

  # ===========================================================================
  # Expressions
  # ===========================================================================

  def expr(n : Crystal::ASTNode) : J
    case n
    when Crystal::NilLiteral then X.node("xnkNilLit")
    when Crystal::BoolLiteral then X.node("xnkBoolLit", boolValue: X.bool(n.value))
    when Crystal::NumberLiteral
      v = n.value.delete('_')
      n.kind.float? ? X.node("xnkFloatLit", literalValue: X.str(v.includes?('.') || v.includes?('e') ? v : v + ".0")) : X.int(v)
    when Crystal::CharLiteral then X.node("xnkCharLit", literalValue: X.str(n.value.to_s))
    when Crystal::StringLiteral then X.node("xnkStringLit", literalValue: X.str(n.value))
    when Crystal::SymbolLiteral then X.node("xnkStringLit", literalValue: X.str(n.value))
    when Crystal::StringInterpolation
      parts = n.expressions.map { |p| p.is_a?(Crystal::StringLiteral) ? X.node("xnkStringLit", literalValue: X.str(p.value)) : expr(p) }
      flags = n.expressions.map { |p| X.bool(!p.is_a?(Crystal::StringLiteral)) }
      X.node("xnkExternal_StringInterp", extInterpParts: X.arr(parts), extInterpIsExpr: X.arr(flags))
    when Crystal::ArrayLiteral
      ct = n.of ? X.node("xnkGenericType", genericTypeName: X.str("Array"), genericBase: X.null,
                         genericArgs: X.arr([type_of(n.of)])) : X.null
      X.node("xnkSequenceLiteral", elements: X.arr(n.elements.map { |e| expr(e) }), collectionType: ct)
    when Crystal::HashLiteral
      entries = n.entries.map { |e| X.node("xnkDictEntry", key: expr(e.key), value: expr(e.value),
                                           isComputed: X.bool(false), isShorthand: X.bool(false)) }
      mt = (of = n.of) ? X.node("xnkMapType", keyType: type_of(of.key), valueType: type_of(of.value)) : X.null
      X.node("xnkMapLiteral", entries: X.arr(entries), mapLiteralType: mt)
    when Crystal::TupleLiteral
      X.node("xnkTupleExpr", elements: X.arr(n.elements.map { |e| expr(e) }), collectionType: X.null)
    when Crystal::RangeLiteral
      hi = n.exclusive? ? X.binary("sub", expr(n.to), X.int("1")) : expr(n.to)
      X.binary("range", expr(n.from), hi)
    when Crystal::Var then X.ident(n.name)
    when Crystal::InstanceVar then X.member(X.node("xnkThisExpr"), n.name.lchop("@"))
    when Crystal::Path
      n.names.size == 1 ? X.ident(n.names[0]) : X.member(expr(Crystal::Path.new(n.names[0..-2])), n.names.last)
    when Crystal::Self then X.node("xnkThisExpr")
    when Crystal::And then X.binary("and", expr(n.left), expr(n.right))
    when Crystal::Or then X.binary("or", expr(n.left), expr(n.right))
    when Crystal::Not then X.node("xnkUnaryExpr", unaryOp: X.str("not"), unaryOperand: expr(n.exp))
    when Crystal::If
      if !n.else.is_a?(Crystal::Nop) && simple?(n.then) && simple?(n.else)
        X.node("xnkExternal_Ternary", extTernaryCondition: expr(n.cond),
               extTernaryThen: expr(single(n.then)), extTernaryElse: expr(single(n.else)))
      else
        X.block(stmt(n))
      end
    when Crystal::Expressions
      n.expressions.size == 1 ? expr(n.expressions[0]) : X.block(stmt(n))
    when Crystal::Call then call_expr(n)
    when Crystal::IsA
      X.binary("istype", expr(n.obj), type_of(n.const))
    when Crystal::Cast, Crystal::NilableCast then expr(n.obj)
    when Crystal::ProcLiteral
      d = n.def
      X.node("xnkLambdaExpr", lambdaParams: X.arr(params(d)), lambdaReturnType: X.null,
             lambdaBody: X.block(stmts_value(d.body, ->(v : J) { X.ret(v) })))
    when Crystal::Assign then X.block(assign(n))
    when Crystal::OpAssign then stmt(n)[0]
    when Crystal::Return, Crystal::Break, Crystal::Next then stmt(n)[0]
    else X.node("xnkUnknown", unknownData: X.str(n.to_s))
    end
  end

  def args_of(n : Crystal::Call) : Array(J)
    res = n.args.map { |a| expr(a) }
    (n.named_args || [] of Crystal::NamedArgument).each do |na|
      res << X.node("xnkArgument", argName: X.str(na.name), argValue: expr(na.value))
    end
    if (b = n.block)
      res << X.node("xnkLambdaExpr", lambdaParams: X.arr(b.args.map { |a|
        X.node("xnkParameter", paramName: X.str(a.name), paramType: X.null, defaultValue: X.null) }),
        lambdaReturnType: X.null,
        lambdaBody: with_scope(b.args.map(&.name)) { X.block(stmts_value(b.body, ->(v : J) { X.ret(v) })) })
    end
    res
  end

  def call_expr(n : Crystal::Call) : J
    obj = n.obj
    name = n.name
    if obj && n.args.size == 1 && BIN_OPS.has_key?(name) && n.block.nil?
      return X.binary(BIN_OPS[name], expr(obj), expr(n.args[0]))
    end
    if obj && n.args.empty? && name == "-"
      return X.node("xnkUnaryExpr", unaryOp: X.str("neg"), unaryOperand: expr(obj))
    end
    if obj && n.args.empty? && name == "!"
      return X.node("xnkUnaryExpr", unaryOp: X.str("not"), unaryOperand: expr(obj))
    end
    if obj && name == "[]"
      return X.node("xnkIndexExpr", indexExpr: expr(obj), indexArgs: X.arr(n.args.map { |a| expr(a) }))
    end
    if obj && name == "[]=" && n.args.size == 2
      return X.asgn(X.node("xnkIndexExpr", indexExpr: expr(obj), indexArgs: X.arr([expr(n.args[0])])),
                    expr(n.args[1]))
    end
    if obj && name == "new"
      return X.call(type_of(obj), args_of(n), ctor: true)
    end
    if obj && name.ends_with?("=") && n.args.size == 1 && !BIN_OPS.has_key?(name)
      # `c.n = 5`: a property set
      return X.asgn(X.member(expr(obj), name.rchop("=")), expr(n.args[0]))
    end
    if obj && name == "nil?" && n.args.empty?
      return X.binary("eq", expr(obj), X.node("xnkNilLit"))
    end
    if obj && name == "not_nil!" && n.args.empty?
      return expr(obj)
    end
    if obj.nil? && name == "super"
      # a method's `super`: the parent's method of the same name; bare,
      # with this method's own arguments
      args = n.args.empty? && !n.has_parentheses? ? @method_params.map { |p| X.ident(p) } : args_of(n)
      return X.call(X.member(X.node("xnkBaseExpr"), @method_name), args)
    end
    if obj.nil?
      return X.call(X.ident(name), args_of(n))
    end
    if n.args.empty? && n.named_args.nil? && n.block.nil? && !n.has_parentheses?
      # `c.n`, `xs.size`: a member read, a field's or a method's
      return X.member(expr(obj), name)
    end
    X.call(X.member(expr(obj), name), args_of(n))
  end
end

# The ivars an `initialize` assigns, typed by the parameter or literal.
class IvarFinder < Crystal::Visitor
  def initialize(@fields : Hash(String, J), @arg_types : Hash(String, J))
  end

  def visit(node : Crystal::Assign)
    t = node.target
    if t.is_a?(Crystal::InstanceVar)
      name = t.name.lchop("@")
      unless @fields.has_key?(name)
        v = node.value
        @fields[name] = case v
                        when Crystal::Var then @arg_types[v.name]? || X.named("Any")
                        when Crystal::NumberLiteral then X.named(v.kind.float? ? "Float64" : "Int32")
                        when Crystal::StringLiteral, Crystal::StringInterpolation then X.named("String")
                        when Crystal::BoolLiteral then X.named("Bool")
                        when Crystal::ArrayLiteral
                          (of = v.of) ? X.node("xnkGenericType", genericTypeName: X.str("Array"),
                                               genericBase: X.null, genericArgs: X.arr([Converter.new.type_of(of)])) : X.named("Any")
                        else X.named("Any")
                        end
      end
    end
    true
  end

  def visit(node : Crystal::ASTNode)
    true
  end
end

# =============================================================================
# The command line (src/parsers/README.md): FILE, or DIR [OUTDIR]
# =============================================================================

SKIPPED_DIRS = %w(node_modules vendor target build obj bin out __pycache__)

# Every .cr file under `dir`, relative to it, in path order.
def sources_under(dir : String, rel = "") : Array(String)
  out = [] of String
  Dir.each_child(File.join(dir, rel)) do |name|
    path = rel.empty? ? name : File.join(rel, name)
    if Dir.exists?(File.join(dir, path))
      out.concat(sources_under(dir, path)) unless name.starts_with?('.') || SKIPPED_DIRS.includes?(name)
    elsif name.ends_with?(".cr")
      out << path
    end
  end
  out.sort
end

def reason(e : Exception) : String
  msg = e.message
  (msg.nil? || msg.empty? ? e.class.name : msg).gsub('\n', ' ')
end

# One file's XLang text; a syntax error is raised as the file's failure.
def convert_path(file : String) : String
  Converter.new.convert_file(File.read(file), file)
rescue e : Crystal::SyntaxException
  raise "syntax error at #{e.line_number}:#{e.column_number}: #{e.message}"
end

# Every .cr file under `dir`, each to `out_dir`/REL.xljs. A file that fails is
# logged and counted; the run goes on. Returns the exit status.
def convert_dir(dir : String, out_dir : String) : Int32
  files = sources_under(dir)
  failures = [] of String
  files.each do |rel|
    begin
      text = convert_path(File.join(dir, rel))
      dest = File.join(out_dir, rel.rchop(".cr") + ".xljs")
      Dir.mkdir_p(File.dirname(dest))
      File.write(dest, text + "\n")
    rescue e
      failures << "#{rel}: #{reason(e)}"
      STDERR.puts "FAIL #{failures.last}"
    end
  end
  STDERR.puts "#{files.size} files: #{files.size - failures.size} converted, #{failures.size} failed"
  failures.each { |m| STDERR.puts "  #{m}" }
  failures.empty? ? 0 : 1
end

if ARGV.size < 1 || ARGV.size > 2
  STDERR.puts "Usage: crystal_to_xlang FILE.cr | DIR [OUTDIR]"
  exit 2
end
path = ARGV[0]
if Dir.exists?(path)
  exit convert_dir(path, ARGV[1]? || path)
end
unless File.file?(path)
  STDERR.puts "#{path}: no such file or directory"
  exit 2
end
begin
  puts convert_path(path)
rescue e
  STDERR.puts "#{path}: #{reason(e)}"
  exit 1
end
