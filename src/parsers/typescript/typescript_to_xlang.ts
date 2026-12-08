/**
 * TypeScript to XLang: reads a TypeScript file with the TypeScript compiler
 * (its parser and type checker) and writes the XLang JSON that
 * src/core/xlangtypes.nim defines, each kind's fields as named there and
 * each operator as the schema spells it (`add`, `lt`).
 *
 * How TypeScript's constructs are written in XLang:
 * - `number` is an IEEE double. A binding of type `number` (local,
 *   parameter, field, a function's result, an array's elements) is an `int`
 *   exactly when every value that flows into it is integral: an integer
 *   literal, `+ - * %` of integral values, a bitwise operator, `.length`,
 *   `Math.floor` and the like, or another integral binding; read to a fixed
 *   point over the whole file. One with no value flowing in (a parameter of
 *   a function the file never calls) stays a double. Anything from `/` is a
 *   double. JavaScript computes the same either way, but past 2^53, where a
 *   double loses precision and an int does not.
 * - An enum is a class of constants: `Color.Red` is 0, `Mode.Slow` "slow", as
 *   JavaScript reads them; the enum as a type is `int` (or `string`).
 * - An interface or type literal with only properties is a data class, and
 *   an object literal constructs its type (the one the checker gives it,
 *   or one made for its shape); an interface with methods is an interface.
 * - `T | null`, `T | undefined` is an Option of T. `null` and `undefined`
 *   are its absence.
 * - A constructor's parameter properties (`private w: number`) are fields it
 *   assigns first; `super(...)` is its base call.
 * - `const {x, y} = p` reads each property once into its name; `const [a, b]
 *   = e` unpacks a tuple, or reads an array's elements by index.
 * - Statements at the top level are the program: they run as `main`, unless
 *   they are only a call of the file's own `main()`.
 *
 * Usage: tsx typescript_to_xlang.ts <input.ts>   (XLang JSON on stdout)
 */

import * as ts from "typescript";
import * as fs from "fs";
import * as path from "path";

type Node = { kind: string; [key: string]: any };

// =============================================================================
// Operators, as the schema spells them
// =============================================================================

const binaryOps: Partial<Record<ts.SyntaxKind, string>> = {
  [ts.SyntaxKind.PlusToken]: "add",
  [ts.SyntaxKind.MinusToken]: "sub",
  [ts.SyntaxKind.AsteriskToken]: "mul",
  [ts.SyntaxKind.SlashToken]: "div",
  [ts.SyntaxKind.PercentToken]: "mod",
  [ts.SyntaxKind.AsteriskAsteriskToken]: "pow",
  [ts.SyntaxKind.AmpersandToken]: "bitand",
  [ts.SyntaxKind.BarToken]: "bitor",
  [ts.SyntaxKind.CaretToken]: "bitxor",
  [ts.SyntaxKind.LessThanLessThanToken]: "shl",
  [ts.SyntaxKind.GreaterThanGreaterThanToken]: "shr",
  [ts.SyntaxKind.GreaterThanGreaterThanGreaterThanToken]: "shru",
  [ts.SyntaxKind.EqualsEqualsToken]: "eq",
  [ts.SyntaxKind.EqualsEqualsEqualsToken]: "eq",
  [ts.SyntaxKind.ExclamationEqualsToken]: "neq",
  [ts.SyntaxKind.ExclamationEqualsEqualsToken]: "neq",
  [ts.SyntaxKind.LessThanToken]: "lt",
  [ts.SyntaxKind.LessThanEqualsToken]: "le",
  [ts.SyntaxKind.GreaterThanToken]: "gt",
  [ts.SyntaxKind.GreaterThanEqualsToken]: "ge",
  [ts.SyntaxKind.AmpersandAmpersandToken]: "and",
  [ts.SyntaxKind.BarBarToken]: "or",
  [ts.SyntaxKind.QuestionQuestionToken]: "nullcoalesce",
  [ts.SyntaxKind.InKeyword]: "in",
  [ts.SyntaxKind.PlusEqualsToken]: "adda",
  [ts.SyntaxKind.MinusEqualsToken]: "suba",
  [ts.SyntaxKind.AsteriskEqualsToken]: "mula",
  [ts.SyntaxKind.SlashEqualsToken]: "diva",
  [ts.SyntaxKind.PercentEqualsToken]: "moda",
  [ts.SyntaxKind.AmpersandEqualsToken]: "bitanda",
  [ts.SyntaxKind.BarEqualsToken]: "bitora",
  [ts.SyntaxKind.CaretEqualsToken]: "bitxora",
  [ts.SyntaxKind.LessThanLessThanEqualsToken]: "shla",
  [ts.SyntaxKind.GreaterThanGreaterThanEqualsToken]: "shra",
  [ts.SyntaxKind.GreaterThanGreaterThanGreaterThanEqualsToken]: "shrua",
  [ts.SyntaxKind.AsteriskAsteriskEqualsToken]: "powa",
  [ts.SyntaxKind.QuestionQuestionEqualsToken]: "nullcoalescea",
};

const compoundOps = new Set([
  ts.SyntaxKind.PlusEqualsToken, ts.SyntaxKind.MinusEqualsToken, ts.SyntaxKind.AsteriskEqualsToken,
  ts.SyntaxKind.SlashEqualsToken, ts.SyntaxKind.PercentEqualsToken, ts.SyntaxKind.AmpersandEqualsToken,
  ts.SyntaxKind.BarEqualsToken, ts.SyntaxKind.CaretEqualsToken, ts.SyntaxKind.LessThanLessThanEqualsToken,
  ts.SyntaxKind.GreaterThanGreaterThanEqualsToken, ts.SyntaxKind.GreaterThanGreaterThanGreaterThanEqualsToken,
  ts.SyntaxKind.AsteriskAsteriskEqualsToken, ts.SyntaxKind.QuestionQuestionEqualsToken,
]);

// =============================================================================
// Small node builders
// =============================================================================

const ident = (name: string): Node => ({ kind: "xnkIdentifier", identName: name });
const block = (stmts: Node[]): Node => ({ kind: "xnkBlockStmt", blockBody: stmts });
const named = (name: string): Node => ({ kind: "xnkNamedType", typeName: name });
const generic = (name: string, args: Node[]): Node =>
  ({ kind: "xnkGenericType", genericTypeName: name, genericBase: null, genericArgs: args });
const member = (e: Node, name: string): Node => ({ kind: "xnkMemberAccessExpr", memberExpr: e, memberName: name });
const call = (callee: Node, args: Node[], ctor = false): Node =>
  ctor ? { kind: "xnkCallExpr", callee, args, isConstructor: true } : { kind: "xnkCallExpr", callee, args };
const asgn = (l: Node, r: Node): Node => ({ kind: "xnkAsgn", asgnLeft: l, asgnRight: r });
const ret = (v: Node | null): Node => ({ kind: "xnkReturnStmt", returnExpr: v });
const intLit = (v: string): Node => ({ kind: "xnkIntLit", literalValue: v });
const strLit = (v: string): Node => ({ kind: "xnkStringLit", literalValue: v });
const param = (name: string, type: Node | null, dflt: Node | null = null): Node =>
  ({ kind: "xnkParameter", paramName: name, paramType: type, defaultValue: dflt });

class Converter {
  private checker: ts.TypeChecker;
  private sf: ts.SourceFile;

  // --- integer inference: slots and the values flowing into them ------------
  /** A slot holds numbers: a symbol's own value, or ("elem") an array's
   *  elements. `int` once proven integral; any non-integral flow demotes. */
  private flows = new Map<string, ts.Expression[]>();    // slot -> values
  private slotFlows = new Map<string, string[]>();       // slot -> slots it takes from
  private forced = new Set<string>();                    // slots known not to be int
  private ints = new Set<string>();
  private symIds = new Map<ts.Symbol, number>();

  // --- synthesized declarations ------------------------------------------------
  private shapeNames = new Map<string, string>();        // a shape's text -> its class
  private extraDecls: Node[] = [];
  private tempCount = 0;
  private enumKinds = new Map<ts.Symbol, "int" | "string">();

  constructor(program: ts.Program, file: string) {
    this.checker = program.getTypeChecker();
    this.sf = program.getSourceFile(file)!;
  }

  // ===========================================================================
  // Integer inference
  // ===========================================================================

  private sym(n: ts.Node): ts.Symbol | undefined {
    let s = this.checker.getSymbolAtLocation(n);
    if (s && (s.flags & ts.SymbolFlags.Alias)) s = this.checker.getAliasedSymbol(s);
    if (s && ts.isShorthandPropertyAssignment(n.parent) && n.parent.name === n) {
      s = this.checker.getShorthandAssignmentValueSymbol(n.parent) ?? s;
    }
    return s;
  }

  private slotOf(s: ts.Symbol | undefined, elem = false): string | undefined {
    if (!s) return undefined;
    if (!this.symIds.has(s)) this.symIds.set(s, this.symIds.size + 1);
    return `${this.symIds.get(s)}${elem ? ".elem" : ""}`;
  }

  /** The slot an expression reads: a name, a property, an array element. */
  private exprSlot(e: ts.Expression): string | undefined {
    e = this.strip(e);
    if (ts.isIdentifier(e)) return this.slotOf(this.sym(e));
    if (ts.isPropertyAccessExpression(e)) return this.slotOf(this.sym(e.name));
    if (ts.isElementAccessExpression(e)) {
      const base = this.exprSlotSymbol(e.expression);
      return this.slotOf(base, true);
    }
    return undefined;
  }

  private exprSlotSymbol(e: ts.Expression): ts.Symbol | undefined {
    e = this.strip(e);
    if (ts.isIdentifier(e)) return this.sym(e);
    if (ts.isPropertyAccessExpression(e)) return this.sym(e.name);
    return undefined;
  }

  private strip(e: ts.Expression): ts.Expression {
    while (ts.isParenthesizedExpression(e) || ts.isAsExpression(e) || ts.isNonNullExpression(e) ||
           ts.isTypeAssertionExpression(e) || ts.isSatisfiesExpression(e)) e = e.expression;
    return e;
  }

  private flow(slot: string | undefined, e: ts.Expression | undefined) {
    if (!slot || !e) return;
    if (!this.flows.has(slot)) this.flows.set(slot, []);
    this.flows.get(slot)!.push(e);
  }

  private flowSlot(slot: string | undefined, from: string | undefined) {
    if (!slot) return;
    if (!from) { this.forced.add(slot); return; }
    if (!this.slotFlows.has(slot)) this.slotFlows.set(slot, []);
    this.slotFlows.get(slot)!.push(from);
  }

  private isNumberType(t: ts.Type): boolean {
    return (t.flags & ts.TypeFlags.NumberLike) !== 0 && (t.flags & ts.TypeFlags.EnumLike) === 0;
  }

  /** The function or method a call or `new` reaches, declared in this file. */
  private calleeDecl(e: ts.CallExpression | ts.NewExpression): ts.SignatureDeclaration | undefined {
    const sig = this.checker.getResolvedSignature(e);
    const d = sig?.getDeclaration();
    return d && d.getSourceFile() === this.sf ? (d as ts.SignatureDeclaration) : undefined;
  }

  private collectFlows(n: ts.Node, fn?: ts.SignatureDeclaration) {
    if (ts.isFunctionDeclaration(n) || ts.isMethodDeclaration(n) || ts.isFunctionExpression(n) ||
        ts.isArrowFunction(n) || ts.isConstructorDeclaration(n) || ts.isGetAccessor(n)) {
      for (const p of n.parameters) {
        if (p.initializer) this.flow(this.slotOf(this.sym(p.name)), p.initializer);
      }
      if (ts.isArrowFunction(n) && !ts.isBlock(n.body)) {
        this.flow(this.fnSlot(n), n.body);
      }
      // a fn used as a value (a callback): whatever calls it is not seen
      if (!this.onlyCalled(n)) for (const p of n.parameters) this.forced.add(this.slotOf(this.sym(p.name))!);
      ts.forEachChild(n, c => this.collectFlows(c, n));
      return;
    }
    if (ts.isVariableDeclaration(n) && ts.isIdentifier(n.name) && n.initializer) {
      const s = this.slotOf(this.sym(n.name));
      this.flow(s, n.initializer);
      if (ts.isArrayLiteralExpression(this.strip(n.initializer))) {
        for (const el of (this.strip(n.initializer) as ts.ArrayLiteralExpression).elements)
          this.flow(this.slotOf(this.sym(n.name), true), el);
      } else {
        this.flowSlot(this.slotOf(this.sym(n.name), true), this.elemSlotOf(n.initializer));
      }
    }
    if (ts.isPropertyDeclaration(n) && n.initializer) {
      this.flow(this.slotOf(this.sym(n.name)), n.initializer);
      if (ts.isArrayLiteralExpression(n.initializer))
        for (const el of n.initializer.elements) this.flow(this.slotOf(this.sym(n.name), true), el);
    }
    if (ts.isParameter(n) && ts.isParameterPropertyDeclaration(n, n.parent)) {
      // `private w: number`: the field takes the parameter
      const props = this.checker.getSymbolsOfParameterPropertyDeclaration(n, (n.name as ts.Identifier).text);
      this.flowSlot(this.slotOf(props[1]), this.slotOf(props[0]));
    }
    if (ts.isBinaryExpression(n)) {
      const k = n.operatorToken.kind;
      if (k === ts.SyntaxKind.EqualsToken) {
        this.flow(this.exprSlot(n.left), n.right);
        if (ts.isArrayLiteralExpression(this.strip(n.right))) {
          for (const el of (this.strip(n.right) as ts.ArrayLiteralExpression).elements)
            this.flow(this.slotOf(this.exprSlotSymbol(n.left), true), el);
        }
      } else if (k === ts.SyntaxKind.SlashEqualsToken) {
        const s = this.exprSlot(n.left);
        if (s) this.forced.add(s);
      } else if (compoundOps.has(k)) {
        this.flow(this.exprSlot(n.left), n.right);
      }
    }
    if (ts.isReturnStatement(n) && n.expression && fn) this.flow(this.fnSlot(fn), n.expression);
    // `{x: 3}`: the property takes 3, both the literal's own and the one of
    // the type it is written for (an interface's field)
    if ((ts.isPropertyAssignment(n) || ts.isShorthandPropertyAssignment(n)) &&
        ts.isObjectLiteralExpression(n.parent)) {
      const value = ts.isPropertyAssignment(n) ? n.initializer : n.name;
      this.flow(this.slotOf(this.checker.getSymbolAtLocation(n.name)), value);
      const ctx = this.checker.getContextualType(n.parent);
      const prop = ctx?.getProperty(n.name.getText(this.sf));
      if (prop) this.flow(this.slotOf(prop), value);
    }
    if (ts.isCallExpression(n) || ts.isNewExpression(n)) {
      const d = this.calleeDecl(n);
      const args = n.arguments ?? ts.factory.createNodeArray();
      if (d) {
        d.parameters.forEach((p, i) => {
          if (p.dotDotDotToken) return;
          if (i < args.length) this.flow(this.slotOf(this.sym(p.name)), args[i]);
        });
      }
      // `xs.push(v)`: the array takes v
      if (ts.isCallExpression(n) && ts.isPropertyAccessExpression(n.expression) &&
          ["push", "unshift"].includes(n.expression.name.text)) {
        const s = this.slotOf(this.exprSlotSymbol(n.expression.expression), true);
        for (const a of args) this.flow(s, a);
      }
    }
    if (ts.isForOfStatement(n) && ts.isVariableDeclarationList(n.initializer) &&
        n.initializer.declarations.length === 1 && ts.isIdentifier(n.initializer.declarations[0].name)) {
      this.flowSlot(this.slotOf(this.sym(n.initializer.declarations[0].name)), this.elemSlotOf(n.expression));
    }
    if (ts.isPrefixUnaryExpression(n) || ts.isPostfixUnaryExpression(n)) {
      // `x++` keeps an int an int
    }
    ts.forEachChild(n, c => this.collectFlows(c, fn));
  }

  /** The slot of an expression's elements, if it is an array read from one. */
  private elemSlotOf(e: ts.Expression): string | undefined {
    const s = this.exprSlotSymbol(e);
    return s ? this.slotOf(s, true) : undefined;
  }

  private fnSlot(fn: ts.SignatureDeclaration): string | undefined {
    if (ts.isArrowFunction(fn) || ts.isFunctionExpression(fn)) {
      const p = fn.parent;
      if (ts.isVariableDeclaration(p)) return this.slotOf(this.sym(p.name), false) + ".ret";
      return undefined;
    }
    return fn.name ? this.slotOf(this.sym(fn.name)) : undefined;
  }

  /** Whether a fn is only ever called by name (never handed on as a value). */
  private onlyCalled(fn: ts.SignatureDeclaration): boolean {
    if (ts.isArrowFunction(fn) || ts.isFunctionExpression(fn)) {
      return ts.isVariableDeclaration(fn.parent);   // `const f = (..) => ..`, called by name
    }
    return true;
  }

  /** Whether `e` is integral, given the slots proven so far. */
  private integral(e: ts.Expression): boolean {
    e = this.strip(e);
    if (ts.isNumericLiteral(e)) return /^[0-9]+$/.test(e.text) && Number.isSafeInteger(Number(e.text));
    if (ts.isBigIntLiteral(e)) return true;
    if (ts.isPrefixUnaryExpression(e)) {
      if (e.operator === ts.SyntaxKind.TildeToken) return true;
      if ([ts.SyntaxKind.MinusToken, ts.SyntaxKind.PlusToken].includes(e.operator)) return this.integral(e.operand);
      if ([ts.SyntaxKind.PlusPlusToken, ts.SyntaxKind.MinusMinusToken].includes(e.operator)) return this.integral(e.operand);
      return false;
    }
    if (ts.isPostfixUnaryExpression(e)) return this.integral(e.operand);
    if (ts.isBinaryExpression(e)) {
      const k = e.operatorToken.kind;
      if ([ts.SyntaxKind.PlusToken, ts.SyntaxKind.MinusToken, ts.SyntaxKind.AsteriskToken,
           ts.SyntaxKind.PercentToken].includes(k)) {
        return this.isNumberType(this.checker.getTypeAtLocation(e)) && this.integral(e.left) && this.integral(e.right);
      }
      if (k === ts.SyntaxKind.AsteriskAsteriskToken) {
        const r = this.strip(e.right);
        return this.integral(e.left) && ts.isNumericLiteral(r) && /^[0-9]+$/.test(r.text);
      }
      if ([ts.SyntaxKind.AmpersandToken, ts.SyntaxKind.BarToken, ts.SyntaxKind.CaretToken,
           ts.SyntaxKind.LessThanLessThanToken, ts.SyntaxKind.GreaterThanGreaterThanToken,
           ts.SyntaxKind.GreaterThanGreaterThanGreaterThanToken].includes(k)) return true;
      if (k === ts.SyntaxKind.EqualsToken || compoundOps.has(k)) return this.integral(e.right);
      if (k === ts.SyntaxKind.CommaToken) return this.integral(e.right);
      if ([ts.SyntaxKind.BarBarToken, ts.SyntaxKind.QuestionQuestionToken].includes(k))
        return this.integral(e.left) && this.integral(e.right);
      return false;
    }
    if (ts.isConditionalExpression(e)) return this.integral(e.whenTrue) && this.integral(e.whenFalse);
    if (ts.isPropertyAccessExpression(e)) {
      if (e.name.text === "length") return true;
      const full = e.getText(this.sf);
      if (["Number.MAX_SAFE_INTEGER", "Number.MIN_SAFE_INTEGER"].includes(full)) return true;
      const t = this.checker.getTypeAtLocation(e);
      if (t.flags & ts.TypeFlags.EnumLike) return true;
      const s = this.exprSlot(e);
      return s !== undefined && this.ints.has(s);
    }
    if (ts.isIdentifier(e)) {
      const s = this.exprSlot(e);
      return s !== undefined && this.ints.has(s);
    }
    if (ts.isElementAccessExpression(e)) {
      const s = this.exprSlot(e);
      return s !== undefined && this.ints.has(s);
    }
    if (ts.isCallExpression(e)) {
      const callee = e.expression;
      if (ts.isPropertyAccessExpression(callee)) {
        const obj = callee.expression.getText(this.sf);
        const m = callee.name.text;
        if (obj === "Math" && ["floor", "ceil", "round", "trunc", "sign"].includes(m)) return true;
        if (obj === "Math" && ["abs", "max", "min"].includes(m)) return e.arguments.every(a => this.integral(a));
        if (["charCodeAt", "codePointAt", "indexOf", "lastIndexOf", "findIndex", "search",
             "localeCompare"].includes(m)) return true;
        if (obj === "Number" && ["parseInt"].includes(m)) return true;
      }
      if (ts.isIdentifier(callee) && callee.text === "parseInt") return true;
      const d = this.calleeDecl(e);
      if (d) {
        const s = this.fnSlot(d);
        return s !== undefined && this.ints.has(s);
      }
      // a call of a local fn value: `const f = (..) => ..; f(x)`
      const s = ts.isIdentifier(callee) ? this.slotOf(this.sym(callee)) + ".ret" : undefined;
      return s !== undefined && this.ints.has(s);
    }
    return false;
  }

  private inferInts() {
    this.collectFlows(this.sf);
    // start from every slot that has a value flowing in, then demote
    const all = new Set<string>([...this.flows.keys(), ...this.slotFlows.keys()]);
    for (const s of all) if (!this.forced.has(s)) this.ints.add(s);
    let changed = true;
    while (changed) {
      changed = false;
      for (const s of [...this.ints]) {
        const ok = (this.flows.get(s) ?? []).every(e => this.integral(e)) &&
                   (this.slotFlows.get(s) ?? []).every(f => this.ints.has(f));
        if (!ok) { this.ints.delete(s); changed = true; }
      }
    }
  }

  // ===========================================================================
  // Types
  // ===========================================================================

  /** A number binding's type: `int` if its slot is proven integral. */
  private numberType(slot: string | undefined): Node {
    return named(slot !== undefined && this.ints.has(slot) ? "int" : "float64");
  }

  /** XLang's type for checker type `t`; `slot` says whether a number in it
   *  is integral (`elemSlot` for an array's elements). */
  private typeOf(t: ts.Type, slot?: string, elemSlot?: string): Node {
    const flags = t.flags;
    if (flags & ts.TypeFlags.EnumLike) {
      const s = t.symbol ?? t.aliasSymbol;
      const decl = s?.declarations?.[0];
      const e = decl && ts.isEnumMember(decl) ? this.checker.getSymbolAtLocation(decl.parent.name) : s;
      return named(e && this.enumKinds.get(e) === "string" ? "string" : "int");
    }
    if (flags & ts.TypeFlags.NumberLike) return this.numberType(slot);
    if (flags & ts.TypeFlags.StringLike) return named("string");
    if (flags & ts.TypeFlags.BooleanLike) return named("bool");
    if (flags & ts.TypeFlags.BigIntLike) return named("int");
    if (flags & (ts.TypeFlags.Void | ts.TypeFlags.Undefined | ts.TypeFlags.Never)) return named("void");
    if (flags & ts.TypeFlags.Union) {
      const u = t as ts.UnionType;
      const real = u.types.filter(x => !(x.flags & (ts.TypeFlags.Null | ts.TypeFlags.Undefined)));
      if (real.length === 1) {
        const inner = this.typeOf(real[0], slot, elemSlot);
        return real.length < u.types.length ? generic("Option", [inner]) : inner;
      }
      if (real.every(x => x.flags & ts.TypeFlags.StringLike)) return named("string");
      if (real.every(x => x.flags & ts.TypeFlags.BooleanLike)) return named("bool");
      if (real.every(x => x.flags & ts.TypeFlags.NumberLike)) return this.numberType(slot);
      return named("Any");
    }
    if (this.checker.isArrayType(t)) {
      const el = this.checker.getTypeArguments(t as ts.TypeReference)[0];
      return generic("Array", [this.typeOf(el, elemSlot)]);
    }
    if (this.checker.isTupleType(t)) {
      const els = this.checker.getTypeArguments(t as ts.TypeReference);
      return { kind: "xnkTupleType", tupleTypeElements: els.map(x => param("", this.typeOf(x))) };
    }
    const sigs = t.getCallSignatures();
    if (sigs.length > 0 && !(t.symbol?.flags & ts.SymbolFlags.Class)) {
      const sig = sigs[0];
      return {
        kind: "xnkFuncType",
        funcParams: sig.getParameters().map(p => this.typeOf(this.checker.getTypeOfSymbol(p))),
        funcReturnType: this.typeOf(sig.getReturnType()),
      };
    }
    const sym = t.aliasSymbol ?? t.symbol;
    if (sym) {
      const name = sym.getName();
      if (["Map", "Set", "ReadonlyMap", "ReadonlySet", "Array", "ReadonlyArray", "Promise"].includes(name)) {
        const args = (t as ts.TypeReference).typeArguments ?? t.aliasTypeArguments ?? [];
        return generic(name.replace("Readonly", ""), args.map(a => this.typeOf(a)));
      }
      if (name === "__object" || name === "__type") return named(this.shapeClass(t));
      if (sym.flags & ts.SymbolFlags.TypeParameter) return named(name);
      return named(name);
    }
    if (flags & ts.TypeFlags.TypeParameter) return named(t.symbol?.getName() ?? "Any");
    return named("Any");
  }

  /** An object literal's anonymous type (`{x: number, y: number}`): a data
   *  class made for its shape, one per shape. */
  private shapeClass(t: ts.Type): string {
    const props = this.checker.getPropertiesOfType(t);
    const key = props.map(p => `${p.getName()}:${this.checker.typeToString(this.checker.getTypeOfSymbol(p))}`).join(",");
    let name = this.shapeNames.get(key);
    if (name) return name;
    name = `Shape${this.shapeNames.size + 1}`;
    this.shapeNames.set(key, name);
    const members = props.map(p => this.field(p.getName(),
      this.typeOf(this.checker.getTypeOfSymbol(p), this.slotOf(p), this.slotOf(p, true)), null, false, false, "public"));
    this.extraDecls.push(this.classDecl(name, [], members, false, false));
    return name;
  }

  private typeOfNode(n: ts.Node, slot?: string, elemSlot?: string): Node {
    return this.typeOf(this.checker.getTypeAtLocation(n), slot, elemSlot);
  }

  /** The type of a declared name (a variable, parameter, field). */
  private declType(name: ts.Node): Node {
    const s = this.sym(name);
    const t = s ? this.checker.getTypeOfSymbolAtLocation(s, name) : this.checker.getTypeAtLocation(name);
    return this.typeOf(this.checker.getBaseTypeOfLiteralType(t), this.slotOf(s), this.slotOf(s, true));
  }

  private returnType(fn: ts.SignatureDeclaration): Node {
    const sig = this.checker.getSignatureFromDeclaration(fn);
    if (!sig) return named("void");
    const t = this.checker.getReturnTypeOfSignature(sig);
    return this.typeOf(this.checker.getBaseTypeOfLiteralType(t), this.fnSlot(fn));
  }

  // ===========================================================================
  // File and declarations
  // ===========================================================================

  convert(): Node {
    this.collectEnums(this.sf);
    this.inferInts();
    const decls: Node[] = [];
    const body: Node[] = [];
    const stmts = this.sf.statements;
    const hasMain = stmts.some(s => ts.isFunctionDeclaration(s) && s.name?.text === "main");
    for (const s of stmts) {
      if (this.isDeclaration(s)) {
        decls.push(...this.convertDeclaration(s));
      } else if (ts.isVariableStatement(s)) {
        decls.push(...this.moduleVariables(s));
      } else if (ts.isImportDeclaration(s)) {
        decls.push({ kind: "xnkImport", importPath: (s.moduleSpecifier as ts.StringLiteral).text });
      } else if (ts.isExportDeclaration(s) || ts.isExportAssignment(s) || ts.isEmptyStatement(s)) {
        // re-exports name nothing this file runs
      } else {
        body.push(...this.convertStatement(s));
      }
    }
    // top-level statements are the program; `main();` beside the file's own
    // `function main` is only its entry
    const onlyMainCall = body.length === 1 && hasMain && body[0].kind === "xnkCallExpr" &&
      body[0].callee.kind === "xnkIdentifier" && body[0].callee.identName === "main" && body[0].args.length === 0;
    if (body.length > 0 && !onlyMainCall) {
      decls.push({
        kind: "xnkFuncDecl", funcName: hasMain ? "programMain" : "main", params: [],
        returnType: named("void"), body: block(body), isAsync: false, funcIsStatic: false,
        funcVisibility: "public", funcGenericParams: [],
      });
    }
    return { kind: "xnkFile", fileName: path.basename(this.sf.fileName), sourceLang: "typescript",
             moduleDecls: [...this.extraDecls, ...decls] };
  }

  private isDeclaration(s: ts.Statement): boolean {
    return ts.isFunctionDeclaration(s) || ts.isClassDeclaration(s) || ts.isInterfaceDeclaration(s) ||
           ts.isEnumDeclaration(s) || ts.isTypeAliasDeclaration(s) || ts.isModuleDeclaration(s);
  }

  private collectEnums(n: ts.Node) {
    if (ts.isEnumDeclaration(n)) {
      const s = this.checker.getSymbolAtLocation(n.name);
      const allString = n.members.length > 0 && n.members.every(m => m.initializer && ts.isStringLiteralLike(m.initializer));
      if (s) this.enumKinds.set(s, allString ? "string" : "int");
    }
    ts.forEachChild(n, c => this.collectEnums(c));
  }

  private convertDeclaration(s: ts.Statement): Node[] {
    if (ts.isFunctionDeclaration(s)) return s.body ? [this.funcDecl(s)] : [];
    if (ts.isClassDeclaration(s)) return [this.convertClass(s)];
    if (ts.isInterfaceDeclaration(s)) return [this.convertInterface(s)];
    if (ts.isEnumDeclaration(s)) return [this.convertEnum(s)];
    if (ts.isTypeAliasDeclaration(s)) return this.convertTypeAlias(s);
    if (ts.isModuleDeclaration(s)) {
      const body = s.body && ts.isModuleBlock(s.body) ? s.body.statements : ts.factory.createNodeArray<ts.Statement>();
      const inner: Node[] = [];
      for (const x of body) {
        if (this.isDeclaration(x)) inner.push(...this.convertDeclaration(x));
        else if (ts.isVariableStatement(x)) inner.push(...this.moduleVariables(x));
      }
      return [{ kind: "xnkNamespace", namespaceName: s.name.getText(this.sf), namespaceBody: inner }];
    }
    return [];
  }

  private visibility(m: ts.Node): "public" | "private" | "protected" {
    const mods = ts.canHaveModifiers(m) ? ts.getModifiers(m) ?? [] : [];
    if (mods.some(x => x.kind === ts.SyntaxKind.PrivateKeyword)) return "private";
    if (mods.some(x => x.kind === ts.SyntaxKind.ProtectedKeyword)) return "protected";
    if (ts.isPrivateIdentifier((m as any).name ?? ts.factory.createIdentifier("x"))) return "private";
    return "public";
  }

  private has(m: ts.Node, kind: ts.SyntaxKind): boolean {
    const mods = ts.canHaveModifiers(m) ? ts.getModifiers(m) ?? [] : [];
    return mods.some(x => x.kind === kind);
  }

  private field(name: string, type: Node, init: Node | null, isStatic: boolean, readonly: boolean,
                vis: string): Node {
    return {
      kind: "xnkFieldDecl", fieldName: name, fieldType: type, fieldInitializer: init,
      fieldIsStatic: isStatic, fieldIsFinal: readonly, fieldIsVolatile: false, fieldIsTransient: false,
      fieldIsPrivate: vis === "private", fieldIsProtected: vis === "protected", fieldIsPublic: vis === "public",
    };
  }

  private classDecl(name: string, bases: Node[], members: Node[], isAbstract: boolean, isStatic: boolean,
                    kind = "xnkClassDecl"): Node {
    return {
      kind, typeNameDecl: name, baseTypes: bases, members,
      typeIsStatic: isStatic, typeIsFinal: false, typeIsAbstract: isAbstract,
      typeIsPrivate: false, typeIsProtected: false, typeIsPublic: true,
    };
  }

  private method(name: string, params: Node[], retType: Node, body: Node, opts: {
    isStatic?: boolean; isAbstract?: boolean; vis?: string; generics?: Node[] } = {}): Node {
    const vis = opts.vis ?? "public";
    return {
      kind: "xnkMethodDecl", receiver: null, methodName: name, mparams: params, mreturnType: retType,
      mbody: body, methodGenericParams: opts.generics ?? [], methodIsAsync: false,
      methodIsStatic: !!opts.isStatic, methodIsAbstract: !!opts.isAbstract, methodIsFinal: false,
      methodIsPrivate: vis === "private", methodIsProtected: vis === "protected", methodIsPublic: vis === "public",
    };
  }

  private generics(tps: ts.NodeArray<ts.TypeParameterDeclaration> | undefined): Node[] {
    return (tps ?? []).map(t => ({ kind: "xnkGenericParameter", genericParamName: t.name.text,
                                   genericParamConstraints: [], bounds: [] }));
  }

  private params(ps: ts.NodeArray<ts.ParameterDeclaration>): Node[] {
    return ps.map(p => param(p.name.getText(this.sf), this.declType(p.name),
                             p.initializer ? this.expr(p.initializer) : null));
  }

  private funcDecl(f: ts.FunctionDeclaration): Node {
    return {
      kind: "xnkFuncDecl", funcName: f.name?.text ?? "anonymous", params: this.params(f.parameters),
      returnType: this.returnType(f), body: this.blockOf(f.body), isAsync: false, funcIsStatic: false,
      funcVisibility: "public", funcGenericParams: this.generics(f.typeParameters),
    };
  }

  private heritage(c: ts.ClassDeclaration | ts.InterfaceDeclaration): Node[] {
    const out: Node[] = [];
    for (const h of c.heritageClauses ?? []) {
      for (const t of h.types) out.push(named(t.expression.getText(this.sf)));
    }
    return out;
  }

  private convertClass(c: ts.ClassDeclaration): Node {
    const name = c.name?.text ?? "Anonymous";
    const members: Node[] = [];
    for (const m of c.members) {
      if (ts.isPropertyDeclaration(m)) {
        const isStatic = this.has(m, ts.SyntaxKind.StaticKeyword);
        members.push(this.field(m.name.getText(this.sf), this.declType(m.name),
          m.initializer ? this.expr(m.initializer) : null, isStatic,
          this.has(m, ts.SyntaxKind.ReadonlyKeyword), this.visibility(m)));
      } else if (ts.isConstructorDeclaration(m)) {
        members.push(...this.convertConstructor(m));
      } else if (ts.isMethodDeclaration(m)) {
        const isAbstract = this.has(m, ts.SyntaxKind.AbstractKeyword) || !m.body;
        members.push(this.method(m.name.getText(this.sf), this.params(m.parameters), this.returnType(m),
          m.body ? this.blockOf(m.body) : block([]),
          { isStatic: this.has(m, ts.SyntaxKind.StaticKeyword), isAbstract, vis: this.visibility(m),
            generics: this.generics(m.typeParameters) }));
      } else if (ts.isGetAccessorDeclaration(m) || ts.isSetAccessorDeclaration(m)) {
        this.accessor(m, c, members);
      }
    }
    return this.classDecl(name, this.heritage(c), members, this.has(c, ts.SyntaxKind.AbstractKeyword), false);
  }

  /** A get/set pair: one property, its getter's body and its setter's (whose
   *  parameter is bound from `value`, as XLang's setter reads it). */
  private accessor(m: ts.GetAccessorDeclaration | ts.SetAccessorDeclaration, c: ts.ClassDeclaration,
                   members: Node[]) {
    const name = m.name.getText(this.sf);
    if (members.some(x => x.kind === "xnkExternal_Property" && x.extPropName === name)) return;
    const getter = c.members.find(x => ts.isGetAccessorDeclaration(x) && x.name.getText(this.sf) === name) as
      ts.GetAccessorDeclaration | undefined;
    const setter = c.members.find(x => ts.isSetAccessorDeclaration(x) && x.name.getText(this.sf) === name) as
      ts.SetAccessorDeclaration | undefined;
    let setterBody: Node | null = null;
    if (setter?.body) {
      const p = setter.parameters[0];
      const bind = { kind: "xnkLetDecl", declName: p.name.getText(this.sf), declType: this.declType(p.name),
                     initializer: ident("value") };
      setterBody = block([bind, ...this.blockOf(setter.body).blockBody]);
    }
    members.push({
      kind: "xnkExternal_Property", extPropName: name,
      extPropType: getter ? this.returnType(getter) : this.declType(setter!.parameters[0].name),
      extPropVisibility: this.visibility(m), extPropIsStatic: this.has(m, ts.SyntaxKind.StaticKeyword),
      extPropHasGetter: !!getter, extPropHasSetter: !!setter,
      extPropGetterBody: getter?.body ? this.blockOf(getter.body) : null,
      extPropSetterBody: setterBody, extPropInitializer: null,
    });
  }

  /** A constructor: its parameter properties are fields it assigns first,
   *  and a `super(...)` statement is its base call. */
  private convertConstructor(m: ts.ConstructorDeclaration): Node[] {
    const out: Node[] = [];
    const assigns: Node[] = [];
    for (const p of m.parameters) {
      if (ts.isParameterPropertyDeclaration(p, m)) {
        const n = p.name.getText(this.sf);
        // the field's own symbol: its slot also takes what `this.n = ...` writes
        const prop = this.checker.getSymbolsOfParameterPropertyDeclaration(p, n)[1];
        const t = this.typeOf(this.checker.getBaseTypeOfLiteralType(this.checker.getTypeOfSymbol(prop)),
                              this.slotOf(prop), this.slotOf(prop, true));
        out.push(this.field(n, t, null, false, this.has(p, ts.SyntaxKind.ReadonlyKeyword), this.visibility(p)));
        assigns.push(asgn(member({ kind: "xnkThisExpr" }, n), ident(n)));
      }
    }
    const inits: Node[] = [];
    const body: Node[] = [];
    for (const s of m.body?.statements ?? []) {
      if (ts.isExpressionStatement(s) && ts.isCallExpression(s.expression) &&
          s.expression.expression.kind === ts.SyntaxKind.SuperKeyword) {
        inits.push({ kind: "xnkBaseCall", arguments: s.expression.arguments.map(a => this.expr(a)) });
      } else {
        body.push(...this.convertStatement(s));
      }
    }
    const vis = this.visibility(m);
    out.push({
      kind: "xnkConstructorDecl", constructorParams: this.params(m.parameters), constructorInitializers: inits,
      constructorBody: block([...assigns, ...body]), constructorIsPrivate: vis === "private",
      constructorIsProtected: vis === "protected", constructorIsPublic: vis === "public",
    });
    return out;
  }

  /** An interface: a data class if it has only properties, else an
   *  interface of its methods. */
  private convertInterface(i: ts.InterfaceDeclaration): Node {
    const methods = i.members.filter(m => ts.isMethodSignature(m));
    if (methods.length === 0) {
      const fields = i.members.filter(ts.isPropertySignature).map(p =>
        this.field(p.name.getText(this.sf), this.declType(p.name), null, false, false, "public"));
      return this.classDecl(i.name.text, [], fields, false, false);
    }
    const members = methods.map(m => {
      const ms = m as ts.MethodSignature;
      return this.method(ms.name.getText(this.sf), this.params(ms.parameters), this.returnType(ms), block([]),
                         { isAbstract: true });
    });
    return this.classDecl(i.name.text, this.heritage(i), members, true, false, "xnkInterfaceDecl");
  }

  /** An enum: a class of constants, as JavaScript reads its members. */
  private convertEnum(e: ts.EnumDeclaration): Node {
    let next = 0;
    const isString = this.enumKinds.get(this.checker.getSymbolAtLocation(e.name)!) === "string";
    const members = e.members.map(m => {
      let value: Node;
      if (m.initializer && ts.isStringLiteralLike(m.initializer)) {
        value = strLit(m.initializer.text);
      } else if (m.initializer && ts.isNumericLiteral(m.initializer)) {
        next = Number(m.initializer.text) + 1;
        value = intLit(String(next - 1));
      } else if (m.initializer) {
        const v = this.checker.getConstantValue(m);
        value = typeof v === "number" ? intLit(String(v)) : this.expr(m.initializer);
        if (typeof v === "number") next = v + 1;
      } else {
        value = intLit(String(next++));
      }
      return this.field(m.name.getText(this.sf), named(isString ? "string" : "int"), value, true, true, "public");
    });
    return this.classDecl(e.name.text, [], members, false, true);
  }

  private convertTypeAlias(a: ts.TypeAliasDeclaration): Node[] {
    const t = a.type;
    if (ts.isTypeLiteralNode(t) && t.members.every(ts.isPropertySignature)) {
      const fields = t.members.map(p => this.field((p as ts.PropertySignature).name.getText(this.sf),
        this.declType((p as ts.PropertySignature).name), null, false, false, "public"));
      return [this.classDecl(a.name.text, [], fields, false, false)];
    }
    return [{ kind: "xnkTypeAlias", aliasName: a.name.text, aliasGenericParams: this.generics(a.typeParameters),
              aliasTarget: this.typeOfNode(a.type) }];
  }

  // ===========================================================================
  // Statements
  // ===========================================================================

  private blockOf(b: ts.Block | ts.Statement | undefined): Node {
    if (!b) return block([]);
    if (ts.isBlock(b)) return block(b.statements.flatMap(s => this.convertStatement(s)));
    return block(this.convertStatement(b));
  }

  private convertVariableStatement(s: ts.VariableStatement): Node[] {
    return this.varList(s.declarationList);
  }

  /** A module-level `const f = (..) => ..`: a function, as JavaScript reads
   *  it (a const is never rebound; only hoisting differs, which a const's
   *  reader cannot see). Anything else at module level is a variable. */
  private moduleVariables(s: ts.VariableStatement): Node[] {
    const isConst = (s.declarationList.flags & ts.NodeFlags.Const) !== 0;
    return s.declarationList.declarations.flatMap(d => {
      const init = d.initializer ? this.strip(d.initializer) : undefined;
      if (isConst && ts.isIdentifier(d.name) && init && (ts.isArrowFunction(init) || ts.isFunctionExpression(init))) {
        const body = ts.isBlock(init.body) ? this.blockOf(init.body) : block([ret(this.expr(init.body))]);
        return [{ kind: "xnkFuncDecl", funcName: d.name.text, params: this.params(init.parameters),
                  returnType: this.returnType(init), body, isAsync: false, funcIsStatic: false,
                  funcVisibility: "public", funcGenericParams: this.generics(init.typeParameters) }];
      }
      return this.varDecl(d, isConst);
    });
  }

  private varList(list: ts.VariableDeclarationList): Node[] {
    const isConst = (list.flags & ts.NodeFlags.Const) !== 0;
    return list.declarations.flatMap(d => this.varDecl(d, isConst));
  }

  private varDecl(d: ts.VariableDeclaration, isConst: boolean): Node[] {
    const kind = isConst ? "xnkLetDecl" : "xnkVarDecl";
    if (ts.isIdentifier(d.name)) {
      // a lambda's own type is exact (its parameters' and result's slots); the
      // checker's function type knows no slots
      const init = d.initializer ? this.strip(d.initializer) : undefined;
      const lam = init && (ts.isArrowFunction(init) || ts.isFunctionExpression(init));
      return [{ kind, declName: d.name.text, declType: lam ? null : this.declType(d.name),
                initializer: d.initializer ? this.expr(d.initializer) : null }];
    }
    if (!d.initializer) return [{ kind: "xnkUnknown", unknownData: d.getText(this.sf) }];
    // destructuring: the value once, then each name read off it
    let source = this.expr(d.initializer);
    const out: Node[] = [];
    const init = this.strip(d.initializer);
    if (!ts.isIdentifier(init)) {
      const tmp = `destructured${++this.tempCount}`;
      out.push({ kind: "xnkLetDecl", declName: tmp, declType: this.typeOfNode(d.initializer), initializer: source });
      source = ident(tmp);
    }
    if (ts.isObjectBindingPattern(d.name)) {
      for (const el of d.name.elements) {
        if (el.dotDotDotToken || !ts.isIdentifier(el.name)) {
          out.push({ kind: "xnkUnknown", unknownData: el.getText(this.sf) });
          continue;
        }
        const prop = el.propertyName ? el.propertyName.getText(this.sf) : el.name.text;
        out.push({ kind, declName: el.name.text, declType: this.declType(el.name), initializer: member(source, prop) });
      }
      return out;
    }
    // [a, b] = e: a tuple's elements, or an array's by index
    const isTuple = this.checker.isTupleType(this.checker.getTypeAtLocation(d.initializer));
    d.name.elements.forEach((el, i) => {
      if (ts.isOmittedExpression(el)) return;
      if (el.dotDotDotToken || !ts.isIdentifier(el.name)) {
        out.push({ kind: "xnkUnknown", unknownData: el.getText(this.sf) });
        return;
      }
      const read = isTuple ? member(source, String(i)) : { kind: "xnkIndexExpr", indexExpr: source, indexArgs: [intLit(String(i))] };
      out.push({ kind, declName: el.name.text, declType: this.declType(el.name), initializer: read });
    });
    return out;
  }

  private convertStatement(s: ts.Statement): Node[] {
    if (ts.isBlock(s)) return [this.blockOf(s)];
    if (ts.isVariableStatement(s)) return this.convertVariableStatement(s);
    if (ts.isExpressionStatement(s)) return [this.expr(s.expression)];
    if (ts.isIfStatement(s)) {
      return [{ kind: "xnkIfStmt", ifCondition: this.expr(s.expression), ifBody: this.blockOf(s.thenStatement),
                elifBranches: [], elseBody: s.elseStatement ? this.blockOf(s.elseStatement) : null }];
    }
    if (ts.isWhileStatement(s)) {
      return [{ kind: "xnkWhileStmt", whileCondition: this.expr(s.expression), whileBody: this.blockOf(s.statement) }];
    }
    if (ts.isDoStatement(s)) {
      return [{ kind: "xnkDoWhileStmt", whileCondition: this.expr(s.expression), whileBody: this.blockOf(s.statement) }];
    }
    if (ts.isForStatement(s)) {
      let init: Node | null = null;
      if (s.initializer) {
        if (ts.isVariableDeclarationList(s.initializer)) {
          const ds = this.varList(s.initializer);
          init = ds.length === 1 ? ds[0] : block(ds);
        } else {
          init = this.expr(s.initializer);
        }
      }
      return [{ kind: "xnkExternal_ForStmt", extForInit: init,
                extForCond: s.condition ? this.expr(s.condition) : null,
                extForIncrement: s.incrementor ? this.expr(s.incrementor) : null,
                extForBody: this.blockOf(s.statement) }];
    }
    if (ts.isForOfStatement(s) || ts.isForInStatement(s)) {
      let v: Node;
      if (ts.isVariableDeclarationList(s.initializer)) {
        const d = s.initializer.declarations[0];
        v = ts.isIdentifier(d.name) ? ident(d.name.text)
          : ts.isArrayBindingPattern(d.name)
            ? { kind: "xnkTupleExpr", elements: d.name.elements.map(e => ts.isBindingElement(e) ? ident(e.name.getText(this.sf)) : ident("_")) }
            : { kind: "xnkUnknown", unknownData: d.getText(this.sf) };
      } else {
        v = this.expr(s.initializer as ts.Expression);
      }
      // `for (k in obj)`: its keys
      const iter = ts.isForInStatement(s)
        ? call(member(ident("Object"), "keys"), [this.expr(s.expression)])
        : this.expr(s.expression);
      return [{ kind: "xnkForeachStmt", foreachVar: v, foreachIter: iter, foreachBody: this.blockOf(s.statement) }];
    }
    if (ts.isSwitchStatement(s)) return [this.convertSwitch(s)];
    if (ts.isTryStatement(s)) {
      const clauses: Node[] = [];
      if (s.catchClause) {
        const v = s.catchClause.variableDeclaration;
        clauses.push({ kind: "xnkCatchStmt", catchType: named("Error"),
                       catchVar: v ? v.name.getText(this.sf) : null, catchBody: this.blockOf(s.catchClause.block) });
      }
      return [{ kind: "xnkTryStmt", tryBody: this.blockOf(s.tryBlock), catchClauses: clauses,
                finallyClause: s.finallyBlock ? { kind: "xnkFinallyStmt", finallyBody: this.blockOf(s.finallyBlock) } : null }];
    }
    if (ts.isReturnStatement(s)) return [ret(s.expression ? this.expr(s.expression) : null)];
    if (ts.isThrowStatement(s)) return [{ kind: "xnkThrowStmt", throwExpr: this.expr(s.expression) }];
    if (ts.isBreakStatement(s)) return [{ kind: "xnkBreakStmt", label: s.label ? s.label.text : null }];
    if (ts.isContinueStatement(s)) return [{ kind: "xnkContinueStmt", label: s.label ? s.label.text : null }];
    if (ts.isLabeledStatement(s)) {
      const inner = this.convertStatement(s.statement);
      return [{ kind: "xnkLabeledStmt", labelName: s.label.text, labeledStmt: inner.length === 1 ? inner[0] : block(inner) }];
    }
    if (ts.isEmptyStatement(s)) return [];
    if (this.isDeclaration(s)) return this.convertDeclaration(s);
    return [{ kind: "xnkUnknown", unknownData: s.getText(this.sf) }];
  }

  /** `switch`: a clause whose statements do not end in a jump falls into the
   *  next, as JavaScript's do. */
  private convertSwitch(s: ts.SwitchStatement): Node {
    const cases: Node[] = [];
    for (const c of s.caseBlock.clauses) {
      const stmts = c.statements.flatMap(x => this.convertStatement(x));
      const last = c.statements[c.statements.length - 1];
      const jumps = last !== undefined && (ts.isBreakStatement(last) || ts.isReturnStatement(last) ||
        ts.isThrowStatement(last) || ts.isContinueStatement(last));
      if (ts.isCaseClause(c)) {
        cases.push({ kind: "xnkCaseClause", caseValues: [this.expr(c.expression)], caseBody: block(stmts),
                     caseFallthrough: !jumps });
      } else {
        cases.push({ kind: "xnkDefaultClause", defaultBody: block(stmts) });
      }
    }
    return { kind: "xnkSwitchStmt", switchExpr: this.expr(s.expression), switchCases: cases };
  }

  // ===========================================================================
  // Expressions
  // ===========================================================================

  private expr(e: ts.Expression): Node {
    if (ts.isParenthesizedExpression(e) || ts.isAsExpression(e) || ts.isNonNullExpression(e) ||
        ts.isTypeAssertionExpression(e) || ts.isSatisfiesExpression(e)) return this.expr(e.expression);
    if (ts.isIdentifier(e)) {
      if (e.text === "undefined") return { kind: "xnkNilLit" };
      return ident(e.text);
    }
    if (ts.isNumericLiteral(e)) {
      const text = e.text;   // the compiler's decimal text: `0x1f` reads "31"
      if (/^[0-9]+$/.test(text) && Number.isSafeInteger(Number(text))) return intLit(text);
      return { kind: "xnkFloatLit", literalValue: String(Number(text)) };
    }
    if (ts.isBigIntLiteral(e)) return intLit(e.text.replace(/n$/, ""));
    if (ts.isStringLiteral(e) || ts.isNoSubstitutionTemplateLiteral(e)) return strLit(e.text);
    if (e.kind === ts.SyntaxKind.TrueKeyword) return { kind: "xnkBoolLit", boolValue: true };
    if (e.kind === ts.SyntaxKind.FalseKeyword) return { kind: "xnkBoolLit", boolValue: false };
    if (e.kind === ts.SyntaxKind.NullKeyword) return { kind: "xnkNilLit" };
    if (e.kind === ts.SyntaxKind.ThisKeyword) return { kind: "xnkThisExpr" };
    if (e.kind === ts.SyntaxKind.SuperKeyword) return { kind: "xnkBaseExpr" };
    if (ts.isTemplateExpression(e)) {
      const parts: Node[] = [];
      const isExpr: boolean[] = [];
      if (e.head.text) { parts.push(strLit(e.head.text)); isExpr.push(false); }
      for (const span of e.templateSpans) {
        parts.push(this.expr(span.expression)); isExpr.push(true);
        if (span.literal.text) { parts.push(strLit(span.literal.text)); isExpr.push(false); }
      }
      return { kind: "xnkExternal_StringInterp", extInterpParts: parts, extInterpIsExpr: isExpr };
    }
    if (ts.isBinaryExpression(e)) return this.binary(e);
    if (ts.isPrefixUnaryExpression(e)) {
      const op = { [ts.SyntaxKind.PlusPlusToken]: "preinc", [ts.SyntaxKind.MinusMinusToken]: "predec",
                   [ts.SyntaxKind.MinusToken]: "neg", [ts.SyntaxKind.PlusToken]: "pos",
                   [ts.SyntaxKind.ExclamationToken]: "not", [ts.SyntaxKind.TildeToken]: "bitnot" }[e.operator];
      return { kind: "xnkUnaryExpr", unaryOp: op, unaryOperand: this.expr(e.operand) };
    }
    if (ts.isPostfixUnaryExpression(e)) {
      const op = e.operator === ts.SyntaxKind.PlusPlusToken ? "postinc" : "postdec";
      return { kind: "xnkUnaryExpr", unaryOp: op, unaryOperand: this.expr(e.operand) };
    }
    if (ts.isConditionalExpression(e)) {
      return { kind: "xnkExternal_Ternary", extTernaryCondition: this.expr(e.condition),
               extTernaryThen: this.expr(e.whenTrue), extTernaryElse: this.expr(e.whenFalse) };
    }
    if (ts.isCallExpression(e)) return this.callExpr(e);
    if (ts.isNewExpression(e)) {
      const t = this.typeOfNode(e);
      return call(t, (e.arguments ?? []).map(a => this.expr(a)), true);
    }
    if (ts.isPropertyAccessExpression(e)) {
      const obj = this.expr(e.expression);
      if (e.questionDotToken) {
        return { kind: "xnkExternal_SafeNavigation", extSafeNavObject: obj, extSafeNavMember: e.name.text };
      }
      return member(obj, e.name.text);
    }
    if (ts.isElementAccessExpression(e)) {
      return { kind: "xnkIndexExpr", indexExpr: this.expr(e.expression), indexArgs: [this.expr(e.argumentExpression)] };
    }
    if (ts.isArrowFunction(e) || ts.isFunctionExpression(e)) return this.lambda(e);
    if (ts.isArrayLiteralExpression(e)) {
      if (e.elements.some(ts.isSpreadElement)) return this.spreadArray(e);
      const t = this.checker.getTypeAtLocation(e);
      if (this.checker.isTupleType(t)) return { kind: "xnkTupleExpr", elements: e.elements.map(x => this.expr(x)) };
      // a TypeScript literal writes no type of its own: the place it goes
      // types it (a declaration's int or double elements)
      return { kind: "xnkSequenceLiteral", elements: e.elements.map(x => this.expr(x)), collectionType: null };
    }
    if (ts.isObjectLiteralExpression(e)) return this.objectLiteral(e);
    if (ts.isTypeOfExpression(e)) {
      // the static type's `typeof`: exact while the checker's type is
      const t = this.checker.getTypeAtLocation(e.expression);
      const word = t.flags & ts.TypeFlags.NumberLike ? "number" : t.flags & ts.TypeFlags.StringLike ? "string"
        : t.flags & ts.TypeFlags.BooleanLike ? "boolean" : t.getCallSignatures().length > 0 ? "function"
        : t.flags & ts.TypeFlags.Undefined ? "undefined" : "object";
      return strLit(word);
    }
    return { kind: "xnkUnknown", unknownData: e.getText(this.sf) };
  }

  /** `[...a, x, ...b]`: `a.concat([x], b)`, as JavaScript's `concat`
   *  flattens arrays one level; a run of plain elements is one array. */
  private spreadArray(e: ts.ArrayLiteralExpression): Node {
    const parts: Node[] = [];
    let run: Node[] = [];
    const flush = () => {
      if (run.length > 0) parts.push({ kind: "xnkSequenceLiteral", elements: run, collectionType: null });
      run = [];
    };
    for (const el of e.elements) {
      if (ts.isSpreadElement(el)) { flush(); parts.push(this.expr(el.expression)); }
      else run.push(this.expr(el));
    }
    flush();
    if (parts.length === 1) return call(member(parts[0], "concat"), []);   // a copy
    return call(member(parts[0], "concat"), parts.slice(1));
  }

  private binary(e: ts.BinaryExpression): Node {
    const k = e.operatorToken.kind;
    if (k === ts.SyntaxKind.EqualsToken) return asgn(this.expr(e.left), this.expr(e.right));
    if (k === ts.SyntaxKind.InstanceOfKeyword) {
      return { kind: "xnkBinaryExpr", binaryOp: "istype", binaryLeft: this.expr(e.left),
               binaryRight: named(e.right.getText(this.sf)) };
    }
    const op = binaryOps[k];
    if (!op) return { kind: "xnkUnknown", unknownData: e.getText(this.sf) };
    return { kind: "xnkBinaryExpr", binaryOp: op, binaryLeft: this.expr(e.left), binaryRight: this.expr(e.right) };
  }

  private callExpr(e: ts.CallExpression): Node {
    const args = e.arguments.map(a => ts.isSpreadElement(a) ? { kind: "xnkUnknown", unknownData: a.getText(this.sf) } : this.expr(a));
    if (e.questionDotToken && ts.isPropertyAccessExpression(e.expression)) {
      return { kind: "xnkUnknown", unknownData: e.getText(this.sf) };
    }
    return call(this.expr(e.expression), args);
  }

  private lambda(f: ts.ArrowFunction | ts.FunctionExpression): Node {
    const body = ts.isBlock(f.body) ? this.blockOf(f.body) : this.expr(f.body);
    return { kind: "xnkLambdaExpr", lambdaParams: this.params(f.parameters),
             lambdaReturnType: this.returnType(f), lambdaBody: body };
  }

  /** `{x: 3, y: 4}`: its type constructed, by field name. */
  private objectLiteral(e: ts.ObjectLiteralExpression): Node {
    const t = this.checker.getContextualType(e) ?? this.checker.getTypeAtLocation(e);
    const real = t.isUnion() ? t.types.find(x => !(x.flags & (ts.TypeFlags.Null | ts.TypeFlags.Undefined))) ?? t : t;
    const type = this.typeOf(real);
    const args: Node[] = [];
    for (const p of e.properties) {
      if (ts.isPropertyAssignment(p)) {
        args.push({ kind: "xnkArgument", argName: p.name.getText(this.sf), argValue: this.expr(p.initializer) });
      } else if (ts.isShorthandPropertyAssignment(p)) {
        args.push({ kind: "xnkArgument", argName: p.name.text, argValue: ident(p.name.text) });
      } else {
        return { kind: "xnkUnknown", unknownData: e.getText(this.sf) };
      }
    }
    return call(type, args, true);
  }
}

// ===========================================================================
// The command line (src/parsers/README.md): FILE, or DIR [OUTDIR]
// ===========================================================================

const OPTIONS: ts.CompilerOptions = { strict: true, target: ts.ScriptTarget.ES2020, noEmit: true };
const SKIPPED_DIRS = new Set(["node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__"]);

/** A source file to convert: `.ts` or `.tsx`, not a declaration file. */
const isSource = (name: string) => /\.tsx?$/.test(name) && !name.endsWith(".d.ts");

function sourcesUnder(dir: string): string[] {
  const out: string[] = [];
  const walk = (d: string) => {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      if (e.isDirectory()) {
        if (!e.name.startsWith(".") && !SKIPPED_DIRS.has(e.name)) walk(path.join(d, e.name));
      } else if (isSource(e.name)) {
        out.push(path.relative(dir, path.join(d, e.name)));
      }
    }
  };
  walk(dir);
  return out.sort();
}

/** One file's XLang text, from a program that holds it. A syntax error is
 *  the file's failure: the parser recovers past it, and what it recovered is
 *  not the program. */
function convertIn(program: ts.Program, file: string): string {
  const sf = program.getSourceFile(file);
  if (!sf) throw new Error("not read");
  const d = program.getSyntacticDiagnostics(sf)[0];
  if (d) {
    const at = sf.getLineAndCharacterOfPosition(d.start ?? 0);
    throw new Error(`syntax error at ${at.line + 1}:${at.character + 1}: ` +
                    ts.flattenDiagnosticMessageText(d.messageText, " "));
  }
  return JSON.stringify(new Converter(program, file).convert(), null, 2) + "\n";
}

const reason = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/\n/g, " ");

/** Every source file under dir, each to out/REL.xljs, from one program (so a
 *  type from another file resolves). A file that fails is logged and
 *  counted; the run goes on. Returns the exit status. */
function convertDir(dir: string, out: string): number {
  const rels = sourcesUnder(dir);
  const program = ts.createProgram(rels.map(r => path.resolve(dir, r)), OPTIONS);
  const failures: string[] = [];
  for (const rel of rels) {
    try {
      const json = convertIn(program, path.resolve(dir, rel));
      const dest = path.join(out, rel.replace(/\.tsx?$/, ".xljs"));
      fs.mkdirSync(path.dirname(dest), { recursive: true });
      fs.writeFileSync(dest, json);
    } catch (e) {
      failures.push(`${rel}: ${reason(e)}`);
      console.error(`FAIL ${failures[failures.length - 1]}`);
    }
  }
  console.error(`${rels.length} files: ${rels.length - failures.length} converted, ${failures.length} failed`);
  for (const m of failures) console.error(`  ${m}`);
  return failures.length > 0 ? 1 : 0;
}

const args = process.argv.slice(2);
if (args.length < 1 || args.length > 2 || !fs.existsSync(args[0])) {
  console.error(args.length >= 1 && args.length <= 2 ? `${args[0]}: no such file or directory`
                                                     : "Usage: tsx typescript_to_xlang.ts FILE.ts | DIR [OUTDIR]");
  process.exit(2);
}
if (fs.statSync(args[0]).isDirectory()) {
  process.exit(convertDir(args[0], args[1] ?? args[0]));
}
try {
  const file = path.resolve(args[0]);
  process.stdout.write(convertIn(ts.createProgram([file], OPTIONS), file));
} catch (e) {
  console.error(`${args[0]}: ${reason(e)}`);
  process.exit(1);
}
