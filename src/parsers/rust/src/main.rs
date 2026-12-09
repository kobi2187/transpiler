/*!
 * Rust to XLang.
 *
 * Reads a Rust source file with `syn` and writes the XLang JSON (`.xljs`) that
 * `src/core/xlangtypes.nim` defines: every node kind and field name here is
 * one of that schema's, which the loader checks (`xlang_schema.nim`) before it
 * decodes a file. Where Rust has no XLang counterpart the construct becomes an
 * `xnkUnknown` that says what was lost, never a node of an invented shape.
 *
 * How Rust maps onto XLang's common subset:
 *
 * - `impl T { .. }` and `impl Trait for T { .. }` are folded into `struct T`
 *   when T is declared in the same scope: methods with a `self` receiver become
 *   its instance methods (`xnkMethodDecl`, `self` dropped from the parameters),
 *   associated fns its statics, and each implemented trait one of its
 *   `baseTypes`. Methods of any other type (an enum's, say) become free fns
 *   whose first parameter is `self`.
 * - A trait is an `xnkInterfaceDecl` of method signatures.
 * - A block's value (the tail expression without a `;`) becomes the `return`
 *   of a fn body, pushed into each branch of a tail `if` or `match`; a `let`
 *   bound to an `if`/`match` with statements in its branches becomes a
 *   declaration followed by that statement, each branch assigning its value.
 *   An `if` whose branches are bare values is an `xnkExternal_Ternary`.
 * - `a..b` is the inclusive XLang range `a .. b-1` (`a..=b` is `a .. b`);
 *   `s[a..b]` is an `xnkSliceExpr`.
 * - Macros whose arguments are expressions (`println!`, `format!`, `assert!`,
 *   `panic!`, ...) become calls of the macro's name with its `!`, arguments
 *   parsed; a target interprets the format strings, since that needs types.
 *   `vec![a, b]` is a sequence literal and `vec![x; n]` the call
 *   `vec::from_elem(x, n)`, the function the standard macro expands to.
 * - `&x` is `x`; `&mut x` is `addrof x`, and a `&mut T` parameter a pointer,
 *   so a target that copies values can write the callee's changes back.
 *   `Box<T>`, `Rc<T>`, `Arc<T>`, `RefCell<T>` and `Cell<T>` are `T`.
 * - `#[test]` fns and `#[cfg(test)]` items are left out: they test the
 *   source, not the library being translated.
 *
 * Usage: rust_to_xlang <input.rs> [output.xljs]
 * The default output is the input with its extension replaced by `.xljs`.
 */

use quote::ToTokens;
use serde_json::{json, Value};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::env;
use std::fs;
use std::process;
use syn::punctuated::Punctuated;
use syn::*;

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() < 2 || args.len() > 3 {
        eprintln!("Usage: rust_to_xlang FILE.rs [OUT.xljs] | DIR [OUTDIR]");
        process::exit(2);
    }
    let input = std::path::Path::new(&args[1]);
    if input.is_dir() {
        let out = if args.len() > 2 { std::path::PathBuf::from(&args[2]) } else { input.to_path_buf() };
        process::exit(convert_dir(input, &out));
    }
    if !input.exists() {
        eprintln!("{}: no such file or directory", args[1]);
        process::exit(2);
    }
    let output_path = if args.len() > 2 {
        args[2].clone()
    } else {
        match args[1].strip_suffix(".rs") {
            Some(stem) => format!("{}.xljs", stem),
            None => format!("{}.xljs", args[1]),
        }
    };
    match convert_path(&args[1], std::path::Path::new(&output_path)) {
        Ok(()) => println!("Successfully generated: {}", output_path),
        Err(err) => {
            eprintln!("{}", err);
            process::exit(1);
        }
    }
}

/// Converts one file to `out`. Runs on a thread of its own, so a panic in the
/// converter is this file's failure (and the thread-local state starts fresh).
fn convert_path(input: &str, out: &std::path::Path) -> std::result::Result<(), String> {
    let input = input.to_string();
    let out = out.to_path_buf();
    let worker = std::thread::Builder::new()
        .stack_size(256 << 20)
        .spawn(move || -> std::result::Result<(), String> {
            let source = fs::read_to_string(&input).map_err(|e| format!("cannot read: {}", e))?;
            let file = syn::parse_file(&source).map_err(|e| {
                let at = e.span().start();
                format!("parse error at {}:{}: {}", at.line, at.column + 1, e)
            })?;
            let xlang = json!({
                "kind": "xnkFile",
                "fileName": input,
                "sourceLang": "rust",
                "moduleDecls": convert_items(&file.items)
            });
            let text = serde_json::to_string_pretty(&xlang).map_err(|e| e.to_string())?;
            if let Some(dir) = out.parent() {
                fs::create_dir_all(dir).map_err(|e| format!("cannot create {}: {}", dir.display(), e))?;
            }
            fs::write(&out, text).map_err(|e| format!("cannot write {}: {}", out.display(), e))
        })
        .map_err(|e| e.to_string())?;
    match worker.join() {
        Ok(r) => r,
        Err(payload) => {
            let msg = payload
                .downcast_ref::<String>()
                .cloned()
                .or_else(|| payload.downcast_ref::<&str>().map(|s| s.to_string()))
                .unwrap_or_else(|| "unknown panic".into());
            Err(format!("converter crashed: {}", msg))
        }
    }
}

/// A hidden, dependency or build output directory: not entered
/// (src/parsers/README.md).
fn skipped_dir(name: &str) -> bool {
    (name.starts_with('.') && name != "." && name != "..")
        || matches!(name, "node_modules" | "vendor" | "target" | "build" | "obj" | "bin" | "out" | "__pycache__")
}

fn collect_rs(dir: &std::path::Path, files: &mut Vec<std::path::PathBuf>) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    let mut entries: Vec<_> = rd.flatten().map(|e| e.path()).collect();
    entries.sort();
    for p in entries {
        let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if p.is_dir() {
            if !skipped_dir(name) {
                collect_rs(&p, files);
            }
        } else if name.ends_with(".rs") {
            files.push(p);
        }
    }
}

/// Every .rs file under `dir`, each to `out/REL.xljs`; a failure is logged
/// and counted, the run goes on. Returns the exit status.
fn convert_dir(dir: &std::path::Path, out: &std::path::Path) -> i32 {
    std::panic::set_hook(Box::new(|_| {})); // a panic is reported as the file's failure
    let mut files = Vec::new();
    collect_rs(dir, &mut files);
    files.sort();
    let mut failures = Vec::new();
    for f in &files {
        let rel = f.strip_prefix(dir).unwrap_or(f);
        let dest = out.join(rel.with_extension("xljs"));
        if let Err(err) = convert_path(&f.to_string_lossy(), &dest) {
            let msg = format!("{}: {}", rel.display(), err.replace('\n', " "));
            eprintln!("FAIL {}", msg);
            failures.push(msg);
        }
    }
    eprintln!("{} files: {} converted, {} failed", files.len(), files.len() - failures.len(), failures.len());
    for m in &failures {
        eprintln!("  {}", m);
    }
    if failures.is_empty() { 0 } else { 1 }
}

thread_local! {
    /// The type an `impl` being converted is for: what `Self` names there.
    static SELF_TYPE: RefCell<Option<String>> = RefCell::new(None);
}

/// Runs `f` with `Self` naming `ty`.
fn with_self<T>(ty: Option<String>, f: impl FnOnce() -> T) -> T {
    let prev = SELF_TYPE.with(|s| s.replace(ty));
    let r = f();
    SELF_TYPE.with(|s| *s.borrow_mut() = prev);
    r
}

thread_local! {
    /// Inside a method folded into its struct, where `self` is the receiver
    /// (`xnkThisExpr`) rather than a parameter.
    static SELF_IS_THIS: Cell<bool> = Cell::new(false);
}

/// Runs `f` with `self` read as the receiver when `this` is true.
fn with_this<T>(this: bool, f: impl FnOnce() -> T) -> T {
    let prev = SELF_IS_THIS.with(|s| s.replace(this));
    let r = f();
    SELF_IS_THIS.with(|s| s.set(prev));
    r
}

/// `name`, or the impl's type when it is `Self`.
fn resolve_self(name: &str) -> String {
    if name == "Self" {
        if let Some(t) = SELF_TYPE.with(|s| s.borrow().clone()) {
            return t;
        }
    }
    name.to_string()
}

// =============================================================================
// Node builders
// =============================================================================

fn ident(name: &str) -> Value {
    json!({"kind": "xnkIdentifier", "identName": name})
}

fn named_type(name: &str) -> Value {
    json!({"kind": "xnkNamedType", "typeName": name})
}

fn unknown(what: &str) -> Value {
    json!({"kind": "xnkUnknown", "unknownData": what})
}

fn block(stmts: Vec<Value>) -> Value {
    json!({"kind": "xnkBlockStmt", "blockBody": stmts})
}

fn int_lit(v: &str) -> Value {
    json!({"kind": "xnkIntLit", "literalValue": v})
}

fn binary(op: &str, l: Value, r: Value) -> Value {
    json!({"kind": "xnkBinaryExpr", "binaryLeft": l, "binaryOp": op, "binaryRight": r})
}

fn unary(op: &str, x: Value) -> Value {
    json!({"kind": "xnkUnaryExpr", "unaryOp": op, "unaryOperand": x})
}

fn member(base: Value, name: &str) -> Value {
    json!({"kind": "xnkMemberAccessExpr", "memberExpr": base, "memberName": name})
}

fn call(callee: Value, args: Vec<Value>) -> Value {
    json!({"kind": "xnkCallExpr", "callee": callee, "args": args, "isConstructor": false})
}

fn ret(v: Option<Value>) -> Value {
    json!({"kind": "xnkReturnStmt", "returnExpr": v})
}

fn asgn(l: Value, r: Value) -> Value {
    json!({"kind": "xnkAsgn", "asgnLeft": l, "asgnRight": r})
}

fn tokens(t: &impl ToTokens) -> String {
    t.to_token_stream().to_string()
}

// =============================================================================
// Items
// =============================================================================

fn is_test_only(attrs: &[Attribute]) -> bool {
    attrs.iter().any(|a| {
        let p = a.path();
        if p.is_ident("test") || p.is_ident("bench") {
            return true;
        }
        p.is_ident("cfg") && tokens(&a.meta).replace(' ', "").contains("(test)")
    })
}

fn item_attrs(item: &Item) -> &[Attribute] {
    match item {
        Item::Const(i) => &i.attrs,
        Item::Enum(i) => &i.attrs,
        Item::Fn(i) => &i.attrs,
        Item::Impl(i) => &i.attrs,
        Item::Mod(i) => &i.attrs,
        Item::Static(i) => &i.attrs,
        Item::Struct(i) => &i.attrs,
        Item::Trait(i) => &i.attrs,
        Item::Type(i) => &i.attrs,
        Item::Use(i) => &i.attrs,
        Item::Macro(i) => &i.attrs,
        _ => &[],
    }
}

/// The name of the type an `impl` is for: `Stack` for `impl<T> Stack<T>`.
fn impl_target(item: &ItemImpl) -> Option<String> {
    if let Type::Path(p) = &*item.self_ty {
        return p.path.segments.last().map(|s| s.ident.to_string());
    }
    None
}

/// The items of one scope (a file or a `mod { }`), with each `impl` folded into
/// the struct it is for when that struct is declared here.
fn convert_items(items: &[Item]) -> Vec<Value> {
    let items: Vec<&Item> = items.iter().filter(|i| !is_test_only(item_attrs(i))).collect();
    let mut structs: Vec<String> = vec![];
    for it in &items {
        if let Item::Struct(s) = it {
            structs.push(s.ident.to_string());
        }
    }
    let mut impls: HashMap<String, Vec<&ItemImpl>> = HashMap::new();
    for it in &items {
        if let Item::Impl(im) = it {
            if let Some(t) = impl_target(im) {
                if structs.contains(&t) {
                    impls.entry(t).or_default().push(im);
                }
            }
        }
    }
    let mut out = vec![];
    for it in &items {
        match it {
            Item::Struct(s) => {
                let own = impls.get(&s.ident.to_string()).cloned().unwrap_or_default();
                out.push(convert_struct(s, &own));
            }
            Item::Impl(im) => {
                let folded = impl_target(im).map(|t| structs.contains(&t)).unwrap_or(false);
                if !folded {
                    out.extend(impl_as_free_fns(im));
                }
            }
            _ => out.extend(convert_item(it)),
        }
    }
    out
}

fn convert_item(item: &Item) -> Vec<Value> {
    match item {
        Item::Const(i) => vec![json!({
            "kind": "xnkConstDecl",
            "declName": i.ident.to_string(),
            "declType": convert_type(&i.ty),
            "initializer": convert_expr(&i.expr)
        })],
        Item::Static(i) => vec![json!({
            "kind": if matches!(i.mutability, StaticMutability::Mut(_)) { "xnkVarDecl" } else { "xnkConstDecl" },
            "declName": i.ident.to_string(),
            "declType": convert_type(&i.ty),
            "initializer": convert_expr(&i.expr)
        })],
        Item::Enum(i) => vec![convert_enum(i)],
        Item::Fn(f) => vec![convert_fn(&f.sig, &f.block, &f.vis)],
        Item::Mod(m) => match &m.content {
            Some((_, items)) => vec![json!({
                "kind": "xnkModule",
                "moduleName": m.ident.to_string(),
                "moduleBody": convert_items(items)
            })],
            None => vec![json!({
                "kind": "xnkModuleDecl",
                "moduleNameDecl": m.ident.to_string(),
                "moduleMembers": []
            })],
        },
        Item::Trait(t) => vec![convert_trait(t)],
        Item::Type(t) => vec![json!({
            "kind": "xnkTypeAlias",
            "aliasName": t.ident.to_string(),
            "aliasGenericParams": type_params(&t.generics),
            "aliasTarget": convert_type(&t.ty)
        })],
        Item::Use(u) => vec![json!({"kind": "xnkImportStmt", "imports": use_paths(&u.tree)})],
        Item::ExternCrate(c) => vec![json!({"kind": "xnkImportStmt", "imports": [c.ident.to_string()]})],
        Item::Struct(s) => vec![convert_struct(s, &[])],
        Item::Impl(im) => impl_as_free_fns(im),
        Item::Macro(m) => vec![unknown(&format!("item macro {}!", tokens(&m.mac.path)))],
        Item::Union(u) => vec![unknown(&format!("union {}", u.ident))],
        Item::TraitAlias(t) => vec![unknown(&format!("trait alias {}", t.ident))],
        Item::ForeignMod(_) => vec![unknown("extern block")],
        _ => vec![unknown("item")],
    }
}

fn use_paths(tree: &UseTree) -> Vec<String> {
    match tree {
        UseTree::Path(p) => use_paths(&p.tree)
            .into_iter()
            .map(|s| format!("{}::{}", p.ident, s))
            .collect(),
        UseTree::Name(n) => vec![n.ident.to_string()],
        UseTree::Rename(r) => vec![r.ident.to_string()],
        UseTree::Glob(_) => vec!["*".to_string()],
        UseTree::Group(g) => g.items.iter().flat_map(use_paths).collect(),
    }
}

fn visibility(vis: &Visibility) -> &'static str {
    match vis {
        Visibility::Inherited => "private",
        _ => "public",
    }
}

fn convert_enum(e: &ItemEnum) -> Value {
    // An enum whose variants carry data is a sum type; one of bare names
    // (with or without discriminants) stays an XLang enum.
    if e.variants.iter().any(|v| !matches!(v.fields, Fields::Unit)) {
        return convert_sum(e);
    }
    json!({
        "kind": "xnkEnumDecl",
        "enumName": e.ident.to_string(),
        "enumMembers": e.variants.iter().map(|v| json!({
            "kind": "xnkEnumMember",
            "enumMemberName": v.ident.to_string(),
            "enumMemberValue": v.discriminant.as_ref().map(|(_, x)| convert_expr(x))
        })).collect::<Vec<_>>(),
        "enumIsPublic": !matches!(e.vis, Visibility::Inherited)
    })
}

/// The type parameters of `g` as `xnkGenericParameter`s (lifetimes and
/// const parameters left out).
fn type_params(g: &Generics) -> Vec<Value> {
    g.type_params().map(|t| json!({
        "kind": "xnkGenericParameter",
        "genericParamName": t.ident.to_string(),
        "genericParamConstraints": [],
        "bounds": []
    })).collect()
}

fn convert_sum(e: &ItemEnum) -> Value {
    let generics = type_params(&e.generics);
    let variants: Vec<Value> = e.variants.iter().map(|v| {
        let (fields, tuple): (Vec<Value>, bool) = match &v.fields {
            Fields::Named(f) => (f.named.iter().enumerate().map(|(i, x)| convert_field(i, x)).collect(), false),
            Fields::Unnamed(f) => (f.unnamed.iter().enumerate().map(|(i, x)| convert_field(i, x)).collect(), true),
            Fields::Unit => (vec![], false),
        };
        json!({"kind": "xnkSumVariant", "variantName": v.ident.to_string(),
               "variantFields": fields, "variantIsTuple": tuple})
    }).collect();
    json!({
        "kind": "xnkSumTypeDecl",
        "sumName": e.ident.to_string(),
        "sumGenericParams": generics,
        "sumVariants": variants,
        "sumIsPublic": !matches!(e.vis, Visibility::Inherited)
    })
}

fn convert_field(i: usize, f: &Field) -> Value {
    json!({
        "kind": "xnkFieldDecl",
        "fieldName": f.ident.as_ref().map(|x| x.to_string()).unwrap_or_else(|| i.to_string()),
        "fieldType": convert_type(&f.ty),
        "fieldInitializer": null,
        "fieldIsPublic": !matches!(f.vis, Visibility::Inherited)
    })
}

fn convert_struct(s: &ItemStruct, impls: &[&ItemImpl]) -> Value {
    let mut members: Vec<Value> = match &s.fields {
        Fields::Named(f) => f.named.iter().enumerate().map(|(i, x)| convert_field(i, x)).collect(),
        Fields::Unnamed(f) => f.unnamed.iter().enumerate().map(|(i, x)| convert_field(i, x)).collect(),
        Fields::Unit => vec![],
    };
    let mut bases = vec![];
    for im in impls {
        if let Some((_, path, _)) = &im.trait_ {
            if let Some(seg) = path.segments.last() {
                bases.push(named_type(&seg.ident.to_string()));
            }
        }
        for item in &im.items {
            if let Some(m) = with_self(impl_target(im), || convert_impl_member(item)) {
                members.push(m);
            }
        }
    }
    json!({
        "kind": "xnkStructDecl",
        "typeNameDecl": s.ident.to_string(),
        "baseTypes": bases,
        "members": members,
        "typeIsPublic": !matches!(s.vis, Visibility::Inherited)
    })
}

fn has_self(sig: &Signature) -> bool {
    matches!(sig.inputs.first(), Some(FnArg::Receiver(_)))
}

fn method_params(sig: &Signature) -> Vec<Value> {
    sig.inputs.iter().filter_map(|a| match a {
        FnArg::Typed(t) => Some(convert_param(t)),
        FnArg::Receiver(_) => None,
    }).collect()
}

/// A member of an `impl` folded into its struct.
fn convert_impl_member(item: &ImplItem) -> Option<Value> {
    match item {
        ImplItem::Fn(f) => {
            if is_test_only(&f.attrs) {
                return None;
            }
            let sig = &f.sig;
            let has_ret = has_return(&sig.output);
            Some(json!({
                "kind": "xnkMethodDecl",
                "receiver": null,
                "methodName": sig.ident.to_string(),
                "mparams": method_params(sig),
                "mreturnType": convert_return_type(&sig.output),
                "mbody": with_this(has_self(sig), || fn_body(&f.block, has_ret)),
                "methodIsAsync": sig.asyncness.is_some(),
                "methodIsStatic": !has_self(sig),
                "methodIsPublic": !matches!(f.vis, Visibility::Inherited),
                "methodIsPrivate": matches!(f.vis, Visibility::Inherited)
            }))
        }
        ImplItem::Const(c) => Some(json!({
            "kind": "xnkFieldDecl",
            "fieldName": c.ident.to_string(),
            "fieldType": convert_type(&c.ty),
            "fieldInitializer": convert_expr(&c.expr),
            "fieldIsStatic": true,
            "fieldIsFinal": true,
            "fieldIsPublic": !matches!(c.vis, Visibility::Inherited)
        })),
        ImplItem::Type(_) => None, // an associated type: types are not lowered
        _ => Some(unknown("impl member")),
    }
}

/// The fns of an `impl` for a type that is not a struct of this scope: free
/// fns, a method's receiver its first parameter `self`.
fn impl_as_free_fns(im: &ItemImpl) -> Vec<Value> {
    with_self(impl_target(im), || impl_fns(im))
}

fn impl_fns(im: &ItemImpl) -> Vec<Value> {
    let self_ty = convert_type(&im.self_ty);
    let mut out = vec![];
    for item in &im.items {
        if let ImplItem::Fn(f) = item {
            if is_test_only(&f.attrs) {
                continue;
            }
            let mut params = vec![];
            if let Some(FnArg::Receiver(r)) = f.sig.inputs.first() {
                let t = if r.reference.is_some() && r.mutability.is_some() {
                    json!({"kind": "xnkPointerType", "referentType": self_ty.clone()})
                } else {
                    self_ty.clone()
                };
                params.push(json!({"kind": "xnkParameter", "paramName": "self",
                                   "paramType": t, "defaultValue": null}));
            }
            params.extend(method_params(&f.sig));
            let has_ret = has_return(&f.sig.output);
            out.push(json!({
                "kind": "xnkFuncDecl",
                "funcName": f.sig.ident.to_string(),
                "params": params,
                "returnType": convert_return_type(&f.sig.output),
                "body": fn_body(&f.block, has_ret),
                "isAsync": f.sig.asyncness.is_some(),
                "funcIsStatic": true,
                "funcVisibility": visibility(&f.vis)
            }));
        }
    }
    out
}

fn convert_trait(t: &ItemTrait) -> Value {
    let members: Vec<Value> = t.items.iter().filter_map(|item| match item {
        TraitItem::Fn(f) => {
            let sig = &f.sig;
            // a default method's body is kept, though an interface holds
            // signatures only: a target decides what to do with it
            let body = match &f.default {
                Some(b) => with_this(has_self(sig), || fn_body(b, has_return(&sig.output))),
                None => block(vec![]),
            };
            Some(json!({
                "kind": "xnkMethodDecl",
                "receiver": null,
                "methodName": sig.ident.to_string(),
                "mparams": method_params(sig),
                "mreturnType": convert_return_type(&sig.output),
                "mbody": body,
                "methodIsAsync": sig.asyncness.is_some(),
                "methodIsStatic": !has_self(sig),
                "methodIsAbstract": f.default.is_none(),
                "methodIsPublic": true
            }))
        }
        TraitItem::Const(c) => Some(json!({
            "kind": "xnkFieldDecl",
            "fieldName": c.ident.to_string(),
            "fieldType": convert_type(&c.ty),
            "fieldInitializer": c.default.as_ref().map(|(_, x)| convert_expr(x)),
            "fieldIsStatic": true,
            "fieldIsFinal": true
        })),
        _ => None,
    }).collect();
    json!({
        "kind": "xnkInterfaceDecl",
        "typeNameDecl": t.ident.to_string(),
        "baseTypes": t.supertraits.iter().filter_map(|b| match b {
            TypeParamBound::Trait(tb) => tb.path.segments.last().map(|s| named_type(&s.ident.to_string())),
            _ => None,
        }).collect::<Vec<_>>(),
        "members": members,
        "typeIsPublic": !matches!(t.vis, Visibility::Inherited)
    })
}

fn convert_fn(sig: &Signature, body: &Block, vis: &Visibility) -> Value {
    json!({
        "kind": "xnkFuncDecl",
        "funcName": sig.ident.to_string(),
        "params": sig.inputs.iter().filter_map(|a| match a {
            FnArg::Typed(t) => Some(convert_param(t)),
            FnArg::Receiver(_) => None,
        }).collect::<Vec<_>>(),
        "returnType": convert_return_type(&sig.output),
        "body": fn_body(body, has_return(&sig.output)),
        "isAsync": sig.asyncness.is_some(),
        "funcIsStatic": true,
        "funcVisibility": visibility(vis)
    })
}

fn convert_param(t: &PatType) -> Value {
    json!({
        "kind": "xnkParameter",
        "paramName": match &*t.pat {
            Pat::Ident(i) => i.ident.to_string(),
            _ => "_".to_string(),
        },
        "paramType": convert_type(&t.ty),
        "defaultValue": null
    })
}

fn has_return(ret: &ReturnType) -> bool {
    match ret {
        ReturnType::Default => false,
        ReturnType::Type(_, t) => !matches!(&**t, Type::Tuple(tt) if tt.elems.is_empty()),
    }
}

fn convert_return_type(ret: &ReturnType) -> Option<Value> {
    match ret {
        ReturnType::Default => None,
        ReturnType::Type(_, t) => Some(convert_type(t)),
    }
}

// =============================================================================
// Blocks and statements
// =============================================================================

/// A fn body: its tail value, when the fn returns one, is the `return`.
fn fn_body(b: &Block, returns: bool) -> Value {
    if !returns {
        return convert_block(b);
    }
    let r = |v| ret(Some(v));
    block(stmts_value(&b.stmts, Some(&r)))
}

fn convert_block(b: &Block) -> Value {
    block(stmts_value(&b.stmts, None))
}

/// The statements of a block; with `sink`, its tail value is handed to it (a
/// `return`, an assignment). A `let` that destructures by a pattern, or that
/// has an `else`, becomes a match whose arm holds the rest of the block: its
/// names are bound exactly there, as in Rust.
fn stmts_value(stmts: &[Stmt], sink: Option<&dyn Fn(Value) -> Value>) -> Vec<Value> {
    let mut out = vec![];
    let n = stmts.len();
    for (i, s) in stmts.iter().enumerate() {
        if let Stmt::Local(l) = s {
            if let Some(m) = pattern_let(l, &stmts[i + 1..], sink) {
                out.push(m);
                return out;
            }
        }
        if i + 1 == n {
            if let (Some(k), Stmt::Expr(e, None)) = (sink, s) {
                out.extend(value_stmts(e, k));
                continue;
            }
        }
        out.extend(convert_stmt(s));
    }
    out
}

/// `let PAT = e;` / `let PAT = e else { .. };` over the statements after it,
/// when the pattern is more than a name or a tuple of names.
fn pattern_let(l: &Local, rest: &[Stmt], sink: Option<&dyn Fn(Value) -> Value>) -> Option<Value> {
    let pat = match &l.pat {
        Pat::Type(t) => &*t.pat,
        p => p,
    };
    let init = l.init.as_ref()?;
    let simple = pat_name(pat).is_some()
        || matches!(pat, Pat::Tuple(t) if t.elems.iter().all(|e| pat_name(e).is_some()));
    if simple && init.diverge.is_none() {
        return None;
    }
    let body = block(stmts_value(rest, sink));
    let mut arms = vec![match_arm(convert_pat(pat), None, body)];
    if let Some((_, els)) = &init.diverge {
        arms.push(match_arm(json!({"kind": "xnkWildcardPattern"}), None,
                            block(vec![convert_expr_stmt(els)])));
    }
    Some(match_stmt(convert_expr(&init.expr), arms))
}

/// An expression that leaves rather than producing a value.
fn diverges(e: &Expr) -> bool {
    match e {
        Expr::Return(_) | Expr::Break(_) | Expr::Continue(_) => true,
        Expr::Macro(m) => {
            let n = macro_name(&m.mac);
            n == "panic" || n == "unreachable" || n == "todo" || n == "unimplemented"
        }
        _ => false,
    }
}

/// The statements that compute `e` and hand its value to `sink` (which builds
/// a `return` or an assignment): pushed into the branches of an `if`, a
/// `match` or a block, so no branch needs to be an expression.
fn value_stmts(e: &Expr, sink: &dyn Fn(Value) -> Value) -> Vec<Value> {
    match e {
        Expr::If(i) if let_cond(&i.cond).is_some() => vec![if_let(i, Some(sink))],
        Expr::If(i) if i.else_branch.is_some() => {
            let then = block_value(&i.then_branch, sink);
            let els = match &i.else_branch {
                Some((_, x)) => match &**x {
                    Expr::Block(b) => block_value(&b.block, sink),
                    other => block(value_stmts(other, sink)),
                },
                None => block(vec![]),
            };
            vec![json!({
                "kind": "xnkIfStmt",
                "ifCondition": convert_expr(&i.cond),
                "ifBody": then,
                "elifBranches": [],
                "elseBody": els
            })]
        }
        Expr::Match(m) => vec![convert_match(m, Some(sink))],
        Expr::Block(b) if b.label.is_none() => vec![block_value(&b.block, sink)],
        Expr::Unsafe(b) => vec![block_value(&b.block, sink)],
        Expr::Paren(p) => value_stmts(&p.expr, sink),
        _ if diverges(e) => vec![convert_expr_stmt(e)],
        _ => vec![sink(convert_expr(e))],
    }
}

fn block_value(b: &Block, sink: &dyn Fn(Value) -> Value) -> Value {
    block(stmts_value(&b.stmts, Some(sink)))
}

fn convert_stmt(s: &Stmt) -> Vec<Value> {
    match s {
        Stmt::Local(l) => convert_local(l),
        Stmt::Item(item) => {
            if is_test_only(item_attrs(item)) {
                vec![]
            } else {
                convert_item(item)
            }
        }
        Stmt::Expr(e, _) => vec![convert_expr_stmt(e)],
        Stmt::Macro(m) => vec![convert_macro(&m.mac)],
    }
}

/// An expression in statement position: an `if` or `match` is the statement.
fn convert_expr_stmt(e: &Expr) -> Value {
    match e {
        Expr::If(i) => convert_if_stmt(i),
        Expr::Match(m) => convert_match(m, None),
        Expr::Block(b) => labeled(&b.label, convert_block(&b.block)),
        Expr::Unsafe(b) => convert_block(&b.block),
        _ => convert_expr(e),
    }
}

fn labeled(label: &Option<Label>, stmt: Value) -> Value {
    match label {
        Some(l) => json!({"kind": "xnkLabeledStmt", "labelName": l.name.ident.to_string(),
                          "labeledStmt": stmt}),
        None => stmt,
    }
}

fn convert_if_stmt(i: &ExprIf) -> Value {
    if let_cond(&i.cond).is_some() {
        return if_let(i, None);
    }
    // `else if` chains become elif branches; an `else if let` ends the chain
    // and is the else branch's one statement
    let mut elifs = vec![];
    let mut els = Value::Null;
    let mut cur = &i.else_branch;
    while let Some((_, x)) = cur {
        match &**x {
            Expr::If(inner) if let_cond(&inner.cond).is_some() => {
                els = block(vec![if_let(inner, None)]);
                break;
            }
            Expr::If(inner) => {
                elifs.push(json!({"condition": convert_expr(&inner.cond),
                                  "body": convert_block(&inner.then_branch)}));
                cur = &inner.else_branch;
            }
            Expr::Block(b) => {
                els = convert_block(&b.block);
                break;
            }
            other => {
                els = block(vec![convert_expr_stmt(other)]);
                break;
            }
        }
    }
    json!({
        "kind": "xnkIfStmt",
        "ifCondition": convert_expr(&i.cond),
        "ifBody": convert_block(&i.then_branch),
        "elifBranches": elifs,
        "elseBody": els
    })
}

fn pat_name(p: &Pat) -> Option<(String, bool)> {
    match p {
        Pat::Ident(i) => Some((i.ident.to_string(), i.mutability.is_some())),
        Pat::Type(t) => pat_name(&t.pat),
        Pat::Wild(_) => Some(("_".to_string(), false)),
        _ => None,
    }
}

/// Whether `e` is an `if`/`match` (or block) that needs statements to produce
/// its value, rather than one expression.
fn needs_stmts(e: &Expr) -> bool {
    match e {
        Expr::Match(_) => true,
        Expr::Block(_) | Expr::Unsafe(_) => true,
        Expr::If(i) => ternary(i).is_none(),
        Expr::Paren(p) => needs_stmts(&p.expr),
        _ => false,
    }
}

fn convert_local(l: &Local) -> Vec<Value> {
    let (ty, pat) = match &l.pat {
        Pat::Type(t) => (Some(convert_type(&t.ty)), &*t.pat),
        p => (None, p),
    };
    let init = l.init.as_ref();
    if init.map(|i| i.diverge.is_some()).unwrap_or(false) {
        return vec![unknown("let-else")];
    }
    if let Some((name, mutable)) = pat_name(pat) {
        let kind = if mutable { "xnkVarDecl" } else { "xnkLetDecl" };
        if name == "_" {
            return match init {
                Some(i) => vec![json!({"kind": "xnkDiscardStmt", "discardExpr": convert_expr(&i.expr)})],
                None => vec![],
            };
        }
        if let Some(i) = init {
            if needs_stmts(&i.expr) {
                // `let x = match c { .. }`: declared, then assigned in each branch
                let target = ident(&name);
                let mut out = vec![json!({"kind": "xnkVarDecl", "declName": name,
                                          "declType": ty, "initializer": null})];
                out.extend(value_stmts(&i.expr, &|v| asgn(target.clone(), v)));
                return out;
            }
        }
        return vec![json!({
            "kind": kind,
            "declName": name,
            "declType": ty,
            "initializer": init.map(|i| convert_expr(&i.expr))
        })];
    }
    if let Pat::Tuple(t) = pat {
        let names: Vec<String> = t.elems.iter()
            .map(|p| pat_name(p).map(|(n, _)| n).unwrap_or_else(|| "_".to_string()))
            .collect();
        if let Some(i) = init {
            return vec![json!({
                "kind": "xnkExternal_Destructure",
                "extDestructKind": "tuple",
                "extDestructSource": convert_expr(&i.expr),
                "extDestructFields": [],
                "extDestructVars": names,
                "extDestructRest": null
            })];
        }
    }
    vec![unknown(&format!("let pattern {}", tokens(pat)))]
}

// =============================================================================
// Match
// =============================================================================

fn match_stmt(subject: Value, arms: Vec<Value>) -> Value {
    json!({"kind": "xnkMatchStmt", "matchSubject": subject, "matchArms": arms})
}

fn match_arm(pattern: Value, guard: Option<Value>, body: Value) -> Value {
    json!({"kind": "xnkMatchArm", "armPattern": pattern, "armGuard": guard, "armBody": body})
}

/// The body of an arm or branch: with `sink`, its value handed on.
fn branch_body(e: &Expr, sink: Option<&dyn Fn(Value) -> Value>) -> Value {
    match (sink, e) {
        (Some(s), Expr::Block(b)) if b.label.is_none() => block_value(&b.block, s),
        (Some(s), other) => block(value_stmts(other, s)),
        (None, Expr::Block(b)) if b.label.is_none() => convert_block(&b.block),
        (None, other) => block(vec![convert_expr_stmt(other)]),
    }
}

/// A `match`: each arm's pattern, guard and body. With `sink`, each arm
/// hands its value on (a `return`, an assignment).
fn convert_match(m: &ExprMatch, sink: Option<&dyn Fn(Value) -> Value>) -> Value {
    let arms = m.arms.iter().map(|arm| match_arm(
        convert_pat(&arm.pat),
        arm.guard.as_ref().map(|(_, g)| convert_expr(g)),
        branch_body(&arm.body, sink),
    )).collect();
    match_stmt(convert_expr(&m.expr), arms)
}

/// The `let` of an `if let` condition, and the `&& cond` after it, if any
/// (a let chain of one `let` and one condition).
fn let_cond(c: &Expr) -> Option<(&ExprLet, Option<&Expr>)> {
    match c {
        Expr::Let(l) => Some((l, None)),
        Expr::Paren(p) => let_cond(&p.expr),
        Expr::Binary(b) if matches!(b.op, BinOp::And(_)) => match &*b.left {
            Expr::Let(l) if !contains_let(&b.right) => Some((l, Some(&*b.right))),
            _ => None,
        },
        _ => None,
    }
}

fn contains_let(e: &Expr) -> bool {
    match e {
        Expr::Let(_) => true,
        Expr::Binary(b) => contains_let(&b.left) || contains_let(&b.right),
        Expr::Paren(p) => contains_let(&p.expr),
        _ => false,
    }
}

/// `if let P = e [&& c] { a } else { b }`: a match of `e` against `P` (with
/// `c` its guard), and `_` for the else branch.
fn if_let(i: &ExprIf, sink: Option<&dyn Fn(Value) -> Value>) -> Value {
    let (l, guard) = let_cond(&i.cond).expect("an if-let condition");
    let then = match sink {
        Some(s) => block_value(&i.then_branch, s),
        None => convert_block(&i.then_branch),
    };
    let els = match &i.else_branch {
        Some((_, x)) => branch_body(x, sink),
        None => block(vec![]),
    };
    match_stmt(convert_expr(&l.expr), vec![
        match_arm(convert_pat(&l.pat), guard.map(convert_expr), then),
        match_arm(json!({"kind": "xnkWildcardPattern"}), None, els),
    ])
}

/// Whether a path names a constant or a unit variant rather than binding a
/// name. Rust's naming rules (enforced by its lints) decide: variants and
/// constants are capitalised, bindings are not.
fn is_constant_name(name: &str) -> bool {
    name.chars().next().map(|c| c.is_uppercase()).unwrap_or(false)
}

/// A path pattern: its last segment the variant (or constant or struct), the
/// rest the type it is qualified by.
fn variant_pattern(p: &Path, positional: Vec<Value>, named: Vec<Value>, rest: bool) -> Value {
    let segs: Vec<String> = p.segments.iter().map(|s| resolve_self(&s.ident.to_string())).collect();
    let (ty, name) = segs.split_at(segs.len() - 1);
    json!({
        "kind": "xnkVariantPattern",
        "patTypeName": ty.join("::"),
        "patVariantName": name[0],
        "patPositional": positional,
        "patNamed": named,
        "patHasRest": rest
    })
}

/// Sub-patterns with an optional `..`, which only a trailing one may be.
fn positional_pats(elems: &Punctuated<Pat, Token![,]>) -> std::result::Result<(Vec<Value>, bool), Value> {
    let mut out = vec![];
    let mut rest = false;
    for e in elems {
        if matches!(e, Pat::Rest(_)) {
            rest = true;
        } else if rest {
            return Err(unknown("pattern with sub-patterns after `..`"));
        } else {
            out.push(convert_pat(e));
        }
    }
    Ok((out, rest))
}

fn convert_pat(p: &Pat) -> Value {
    match p {
        Pat::Wild(_) => json!({"kind": "xnkWildcardPattern"}),
        Pat::Ident(i) => {
            let name = i.ident.to_string();
            if i.subpat.is_none() && i.by_ref.is_none() && i.mutability.is_none() && is_constant_name(&name) {
                return json!({"kind": "xnkVariantPattern", "patTypeName": "",
                              "patVariantName": name, "patPositional": [],
                              "patNamed": [], "patHasRest": false});
            }
            json!({"kind": "xnkBindingPattern", "bindName": name,
                   "bindSubpattern": i.subpat.as_ref().map(|(_, s)| convert_pat(s))})
        }
        Pat::Lit(l) => convert_expr(&Expr::Lit(l.clone())),
        Pat::Range(r) => range_value(r).unwrap_or_else(|| unknown("open range pattern")),
        Pat::Path(p) => variant_pattern(&p.path, vec![], vec![], false),
        Pat::TupleStruct(t) => match positional_pats(&t.elems) {
            Ok((pos, rest)) => variant_pattern(&t.path, pos, vec![], rest),
            Err(u) => u,
        },
        Pat::Struct(st) => {
            let named = st.fields.iter().map(|f| json!({
                "kind": "xnkFieldPattern",
                "fieldPatName": match &f.member {
                    Member::Named(i) => i.to_string(),
                    Member::Unnamed(i) => i.index.to_string(),
                },
                "fieldPatPattern": convert_pat(&f.pat)
            })).collect();
            variant_pattern(&st.path, vec![], named, st.rest.is_some())
        }
        Pat::Tuple(t) => match positional_pats(&t.elems) {
            Ok((pos, false)) => json!({"kind": "xnkTuplePattern", "tuplePatElements": pos}),
            Ok((_, true)) => unknown("tuple pattern with `..`"),
            Err(u) => u,
        },
        Pat::Or(o) => json!({"kind": "xnkOrPattern",
                             "orAlternatives": o.cases.iter().map(convert_pat).collect::<Vec<_>>()}),
        Pat::Paren(p) => convert_pat(&p.pat),
        Pat::Reference(r) => convert_pat(&r.pat),
        Pat::Type(t) => convert_pat(&t.pat),
        Pat::Slice(_) => unknown("slice pattern"),
        _ => unknown(&format!("pattern {}", tokens(p))),
    }
}

// =============================================================================
// Expressions
// =============================================================================

fn bin_op(op: &BinOp) -> &'static str {
    match op {
        BinOp::Add(_) => "add",
        BinOp::Sub(_) => "sub",
        BinOp::Mul(_) => "mul",
        BinOp::Div(_) => "div",
        BinOp::Rem(_) => "mod",
        BinOp::And(_) => "and",
        BinOp::Or(_) => "or",
        BinOp::BitXor(_) => "bitxor",
        BinOp::BitAnd(_) => "bitand",
        BinOp::BitOr(_) => "bitor",
        BinOp::Shl(_) => "shl",
        BinOp::Shr(_) => "shr",
        BinOp::Eq(_) => "eq",
        BinOp::Lt(_) => "lt",
        BinOp::Le(_) => "le",
        BinOp::Ne(_) => "neq",
        BinOp::Ge(_) => "ge",
        BinOp::Gt(_) => "gt",
        BinOp::AddAssign(_) => "adda",
        BinOp::SubAssign(_) => "suba",
        BinOp::MulAssign(_) => "mula",
        BinOp::DivAssign(_) => "diva",
        BinOp::RemAssign(_) => "moda",
        BinOp::BitXorAssign(_) => "bitxora",
        BinOp::BitAndAssign(_) => "bitanda",
        BinOp::BitOrAssign(_) => "bitora",
        BinOp::ShlAssign(_) => "shla",
        BinOp::ShrAssign(_) => "shra",
        _ => "add",
    }
}

/// `if c { a } else { b }` whose branches are single values: a ternary.
fn ternary(i: &ExprIf) -> Option<Value> {
    fn only_value(b: &Block) -> Option<&Expr> {
        if b.stmts.len() == 1 {
            if let Stmt::Expr(e, None) = &b.stmts[0] {
                if !matches!(e, Expr::If(_) | Expr::Match(_) | Expr::Block(_)) && !diverges(e) {
                    return Some(e);
                }
            }
        }
        None
    }
    if let_cond(&i.cond).is_some() || contains_let(&i.cond) {
        return None;
    }
    let then = only_value(&i.then_branch)?;
    let els = match &i.else_branch {
        Some((_, x)) => match &**x {
            Expr::Block(b) => convert_expr(only_value(&b.block)?),
            Expr::If(inner) => ternary(inner)?,
            _ => return None,
        },
        None => return None,
    };
    Some(json!({
        "kind": "xnkExternal_Ternary",
        "extTernaryCondition": convert_expr(&i.cond),
        "extTernaryThen": convert_expr(then),
        "extTernaryElse": els
    }))
}

/// `a..b` as XLang's inclusive range; None for an open one (`a..`).
fn range_value(r: &ExprRange) -> Option<Value> {
    let lo = r.start.as_ref().map(|x| convert_expr(x)).unwrap_or_else(|| int_lit("0"));
    let hi = convert_expr(r.end.as_ref()?);
    let hi = match r.limits {
        RangeLimits::Closed(_) => hi,
        RangeLimits::HalfOpen(_) => binary("sub", hi, int_lit("1")),
    };
    Some(binary("range", lo, hi))
}

fn convert_path_expr(p: &Path) -> Value {
    let segs: Vec<String> = p.segments.iter().map(|s| s.ident.to_string()).collect();
    let mut v = if segs[0] == "self" && SELF_IS_THIS.with(|s| s.get()) {
        json!({"kind": "xnkThisExpr"})
    } else {
        ident(&resolve_self(&segs[0]))
    };
    for s in &segs[1..] {
        v = member(v, s);
    }
    v
}

fn convert_expr(e: &Expr) -> Value {
    match e {
        Expr::Array(a) => json!({
            "kind": "xnkSequenceLiteral",
            "elements": a.elems.iter().map(convert_expr).collect::<Vec<_>>(),
            "collectionType": null
        }),
        Expr::Assign(a) => asgn(convert_expr(&a.left), convert_expr(&a.right)),
        Expr::Await(a) => unary("await", convert_expr(&a.base)),
        Expr::Binary(b) => binary(bin_op(&b.op), convert_expr(&b.left), convert_expr(&b.right)),
        Expr::Block(b) => labeled(&b.label, convert_block(&b.block)),
        Expr::Break(b) => {
            if b.expr.is_some() {
                unknown("break with a value")
            } else {
                json!({"kind": "xnkBreakStmt", "label": b.label.as_ref().map(|l| l.ident.to_string())})
            }
        }
        Expr::Call(c) => {
            let callee = convert_expr(&c.func);
            call(callee, c.args.iter().map(convert_expr).collect())
        }
        Expr::Cast(c) => json!({"kind": "xnkCastExpr", "castExpr": convert_expr(&c.expr),
                                "castType": convert_type(&c.ty)}),
        Expr::Closure(c) => {
            let body = match &*c.body {
                Expr::Block(b) => {
                    let returns = !matches!(c.output, ReturnType::Default) ||
                        matches!(b.block.stmts.last(), Some(Stmt::Expr(_, None)));
                    fn_body(&b.block, returns)
                }
                other => block(vec![ret(Some(convert_expr(other)))]),
            };
            json!({
                "kind": "xnkLambdaExpr",
                "lambdaParams": c.inputs.iter().map(|p| match p {
                    Pat::Type(t) => convert_param(t),
                    other => json!({"kind": "xnkParameter",
                                    "paramName": pat_name(other).map(|(n, _)| n).unwrap_or_else(|| "_".to_string()),
                                    "paramType": null, "defaultValue": null}),
                }).collect::<Vec<_>>(),
                "lambdaReturnType": convert_return_type(&c.output),
                "lambdaBody": body
            })
        }
        Expr::Continue(c) => json!({"kind": "xnkContinueStmt",
                                    "label": c.label.as_ref().map(|l| l.ident.to_string())}),
        Expr::Field(f) => member(convert_expr(&f.base), &match &f.member {
            Member::Named(i) => i.to_string(),
            Member::Unnamed(i) => i.index.to_string(),
        }),
        Expr::ForLoop(f) => {
            let var = match &*f.pat {
                Pat::Tuple(t) => json!({"kind": "xnkTupleExpr",
                    "elements": t.elems.iter().map(|p| ident(&pat_name(p).map(|(n, _)| n).unwrap_or_else(|| "_".to_string()))).collect::<Vec<_>>(),
                    "collectionType": null}),
                p => ident(&pat_name(p).map(|(n, _)| n).unwrap_or_else(|| "_".to_string())),
            };
            let iter = match &*f.expr {
                Expr::Range(r) => range_value(r).unwrap_or_else(|| unknown("open range")),
                other => convert_expr(other),
            };
            labeled(&f.label, json!({"kind": "xnkForeachStmt", "foreachVar": var,
                                     "foreachIter": iter, "foreachBody": convert_block(&f.body)}))
        }
        Expr::Group(g) => convert_expr(&g.expr),
        Expr::If(i) => ternary(i).unwrap_or_else(|| unknown("if expression with statements")),
        Expr::Index(i) => match &*i.index {
            Expr::Range(r) => json!({
                "kind": "xnkSliceExpr",
                "sliceExpr": convert_expr(&i.expr),
                "sliceStart": r.start.as_ref().map(|x| convert_expr(x)),
                "sliceEnd": r.end.as_ref().map(|x| match r.limits {
                    RangeLimits::Closed(_) => binary("add", convert_expr(x), int_lit("1")),
                    RangeLimits::HalfOpen(_) => convert_expr(x),
                }),
                "sliceStep": null
            }),
            idx => json!({"kind": "xnkIndexExpr", "indexExpr": convert_expr(&i.expr),
                          "indexArgs": [convert_expr(idx)]}),
        },
        Expr::Infer(_) => ident("_"),
        Expr::Let(_) => unknown("if-let / while-let pattern"),
        Expr::Lit(l) => convert_lit(&l.lit),
        Expr::Loop(l) => labeled(&l.label, json!({"kind": "xnkWhileStmt",
            "whileCondition": {"kind": "xnkBoolLit", "boolValue": true},
            "whileBody": convert_block(&l.body)})),
        Expr::Macro(m) => convert_macro(&m.mac),
        Expr::Match(_) => unknown("match expression"),
        Expr::MethodCall(m) => call(member(convert_expr(&m.receiver), &m.method.to_string()),
                                    m.args.iter().map(convert_expr).collect()),
        Expr::Paren(p) => convert_expr(&p.expr),
        Expr::Path(p) => convert_path_expr(&p.path),
        Expr::Range(r) => range_value(r).unwrap_or_else(|| unknown("open range")),
        Expr::Reference(r) => {
            if r.mutability.is_some() {
                unary("addrof", convert_expr(&r.expr))
            } else {
                convert_expr(&r.expr)
            }
        }
        Expr::Repeat(r) => call(member(ident("vec"), "from_elem"),
                                vec![convert_expr(&r.expr), convert_expr(&r.len)]),
        Expr::Return(r) => ret(r.expr.as_ref().map(|x| convert_expr(x))),
        Expr::Struct(s) => {
            if s.rest.is_some() {
                return unknown("struct update syntax (..base)");
            }
            json!({
                "kind": "xnkCallExpr",
                "callee": convert_path_expr(&s.path),
                "args": s.fields.iter().map(|f| json!({
                    "kind": "xnkArgument",
                    "argName": match &f.member {
                        Member::Named(i) => i.to_string(),
                        Member::Unnamed(i) => i.index.to_string(),
                    },
                    "argValue": convert_expr(&f.expr)
                })).collect::<Vec<_>>(),
                "isConstructor": true
            })
        }
        Expr::Try(t) => json!({"kind": "xnkPropagateExpr", "propagated": convert_expr(&t.expr)}),
        Expr::Tuple(t) => {
            if t.elems.is_empty() {
                json!({"kind": "xnkEmptyStmt"})
            } else {
                json!({"kind": "xnkTupleExpr",
                       "elements": t.elems.iter().map(convert_expr).collect::<Vec<_>>(),
                       "collectionType": null})
            }
        }
        Expr::Unary(u) => unary(match u.op {
            UnOp::Deref(_) => "deref",
            UnOp::Not(_) => "not",
            UnOp::Neg(_) => "neg",
            _ => "not",
        }, convert_expr(&u.expr)),
        Expr::Unsafe(u) => convert_block(&u.block),
        Expr::While(w) => labeled(&w.label, match &*w.cond {
            Expr::Let(l) => json!({
                // `while let P = e { body }`: loop, match, leave on no match
                "kind": "xnkWhileStmt",
                "whileCondition": {"kind": "xnkBoolLit", "boolValue": true},
                "whileBody": block(vec![match_stmt(convert_expr(&l.expr), vec![
                    match_arm(convert_pat(&l.pat), None, convert_block(&w.body)),
                    match_arm(json!({"kind": "xnkWildcardPattern"}), None,
                              block(vec![json!({"kind": "xnkBreakStmt", "label": null})])),
                ])])
            }),
            c => json!({"kind": "xnkWhileStmt", "whileCondition": convert_expr(c),
                        "whileBody": convert_block(&w.body)}),
        }),
        Expr::Yield(y) => json!({"kind": "xnkIteratorYield",
                                 "iteratorYieldValue": y.expr.as_ref().map(|x| convert_expr(x))}),
        _ => unknown(&format!("expression {}", tokens(e))),
    }
}

fn macro_name(m: &Macro) -> String {
    m.path.segments.last().map(|s| s.ident.to_string()).unwrap_or_default()
}

/// A macro call. `vec!` is a list; one whose arguments parse as expressions is
/// a call of `name!`; any other is not translated.
fn convert_macro(m: &Macro) -> Value {
    let name = macro_name(m);
    if name == "vec" {
        if let Ok(r) = m.parse_body::<ExprRepeatBody>() {
            return call(member(ident("vec"), "from_elem"), vec![convert_expr(&r.0), convert_expr(&r.1)]);
        }
    }
    match m.parse_body_with(Punctuated::<Expr, Token![,]>::parse_terminated) {
        Ok(args) => {
            let args: Vec<Value> = args.iter().map(convert_expr).collect();
            if name == "vec" {
                json!({"kind": "xnkSequenceLiteral", "elements": args, "collectionType": null})
            } else {
                call(ident(&format!("{}!", name)), args)
            }
        }
        Err(_) => unknown(&format!("macro {}!", name)),
    }
}

/// `x; n` inside `vec![...]`.
struct ExprRepeatBody(Expr, Expr);

impl syn::parse::Parse for ExprRepeatBody {
    fn parse(input: syn::parse::ParseStream) -> Result<Self> {
        let x: Expr = input.parse()?;
        input.parse::<Token![;]>()?;
        let n: Expr = input.parse()?;
        Ok(ExprRepeatBody(x, n))
    }
}

fn convert_lit(l: &Lit) -> Value {
    match l {
        Lit::Str(s) => json!({"kind": "xnkStringLit", "literalValue": s.value()}),
        Lit::ByteStr(s) => json!({"kind": "xnkSequenceLiteral",
            "elements": s.value().iter().map(|b| int_lit(&b.to_string())).collect::<Vec<_>>(),
            "collectionType": {"kind": "xnkArrayType", "elementType": named_type("u8"), "arraySize": null}}),
        Lit::Byte(b) => int_lit(&b.value().to_string()),
        Lit::Char(c) => json!({"kind": "xnkCharLit", "literalValue": c.value().to_string()}),
        Lit::Int(i) => int_lit(i.base10_digits()),
        Lit::Float(f) => json!({"kind": "xnkFloatLit", "literalValue": f.base10_digits()}),
        Lit::Bool(b) => json!({"kind": "xnkBoolLit", "boolValue": b.value}),
        _ => unknown("literal"),
    }
}

// =============================================================================
// Types
// =============================================================================

/// Wrappers that only manage ownership or sharing: the value they hold.
const TRANSPARENT: [&str; 6] = ["Box", "Rc", "Arc", "RefCell", "Cell", "Cow"];

fn convert_type(t: &Type) -> Value {
    match t {
        Type::Array(a) => json!({"kind": "xnkArrayType", "elementType": convert_type(&a.elem),
                                 "arraySize": convert_expr(&a.len)}),
        Type::Slice(s) => json!({"kind": "xnkArrayType", "elementType": convert_type(&s.elem),
                                 "arraySize": null}),
        Type::Reference(r) => {
            let inner = convert_type(&r.elem);
            if r.mutability.is_some() {
                json!({"kind": "xnkPointerType", "referentType": inner})
            } else {
                inner
            }
        }
        Type::Ptr(p) => json!({"kind": "xnkPointerType", "referentType": convert_type(&p.elem)}),
        Type::Paren(p) => convert_type(&p.elem),
        Type::Group(g) => convert_type(&g.elem),
        Type::Tuple(tt) => {
            if tt.elems.is_empty() {
                named_type("void")
            } else {
                json!({"kind": "xnkTupleType",
                       "tupleTypeElements": tt.elems.iter().map(convert_type).collect::<Vec<_>>()})
            }
        }
        Type::BareFn(f) => json!({
            "kind": "xnkFuncType",
            "funcParams": f.inputs.iter().map(|a| json!({
                "kind": "xnkParameter",
                "paramName": a.name.as_ref().map(|(n, _)| n.to_string()).unwrap_or_default(),
                "paramType": convert_type(&a.ty),
                "defaultValue": null
            })).collect::<Vec<_>>(),
            "funcReturnType": convert_return_type(&f.output)
        }),
        Type::ImplTrait(i) => bound_type(i.bounds.iter()),
        Type::TraitObject(o) => bound_type(o.bounds.iter()),
        Type::Never(_) => named_type("void"),
        Type::Path(p) => convert_type_path(&p.path),
        _ => named_type(&tokens(t)),
    }
}

/// `impl Fn(i32) -> i32` and `dyn Shape`: the first trait bound, a fn type
/// when it is one of the Fn traits.
fn bound_type<'a>(mut bounds: impl Iterator<Item = &'a TypeParamBound>) -> Value {
    while let Some(b) = bounds.next() {
        if let TypeParamBound::Trait(tb) = b {
            if let Some(seg) = tb.path.segments.last() {
                let n = seg.ident.to_string();
                if n == "Fn" || n == "FnMut" || n == "FnOnce" {
                    if let PathArguments::Parenthesized(pa) = &seg.arguments {
                        return json!({
                            "kind": "xnkFuncType",
                            "funcParams": pa.inputs.iter().enumerate().map(|(i, t)| json!({
                                "kind": "xnkParameter", "paramName": format!("a{}", i),
                                "paramType": convert_type(t), "defaultValue": null
                            })).collect::<Vec<_>>(),
                            "funcReturnType": convert_return_type(&pa.output)
                        });
                    }
                }
                return named_type(&n);
            }
        }
    }
    named_type("unknown")
}

fn convert_type_path(p: &Path) -> Value {
    let seg = match p.segments.last() {
        Some(s) => s,
        None => return named_type("unknown"),
    };
    let name = resolve_self(&seg.ident.to_string());
    let args: Vec<Value> = match &seg.arguments {
        PathArguments::AngleBracketed(a) => a.args.iter().filter_map(|g| match g {
            GenericArgument::Type(t) => Some(convert_type(t)),
            _ => None,
        }).collect(),
        _ => vec![],
    };
    if TRANSPARENT.contains(&name.as_str()) && args.len() == 1 {
        return args.into_iter().next().unwrap();
    }
    if args.is_empty() {
        named_type(&name)
    } else {
        json!({"kind": "xnkGenericName", "genericNameIdentifier": name, "genericNameArgs": args})
    }
}
