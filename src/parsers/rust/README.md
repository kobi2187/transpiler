# Rust to XLang

Reads a Rust source file with the `syn` crate and writes XLang JSON (`.xljs`)
in the schema `src/core/xlangtypes.nim` defines. Every node kind and field it
writes is one of that schema's; the loader checks this (`xlang_schema.nim`)
before it decodes a file, and `xljs_check` reports any departure.

```sh
cd src/parsers/rust
cargo build --release
./target/release/rust_to_xlang lib.rs            # writes lib.xljs
./target/release/rust_to_xlang lib.rs out.xljs
```

## How Rust maps onto XLang

| Rust | XLang |
|---|---|
| `struct T` plus every `impl T` / `impl Trait for T` in the same scope | one `xnkStructDecl`: fields, then the impls' methods (`xnkMethodDecl`; a `self` receiver makes an instance method, none a static), associated consts as static final fields, each implemented trait in `baseTypes` |
| `impl` of a type that is not a struct of the scope (an enum, a foreign type) | free fns; a method's receiver is its first parameter `self` |
| `trait` | `xnkInterfaceDecl` of method signatures (a default body is kept in `mbody`) |
| `enum` of unit variants | `xnkEnumDecl` |
| `enum` with data-carrying variants | not translated (`xnkUnknown`): XLang has no sum type |
| `self` in a method of a struct | `xnkThisExpr`; in a free fn made from an enum's impl it is the parameter `self` |
| `let x = e` / `let mut x = e` | `xnkLetDecl` / `xnkVarDecl`; `let (a, b) = e` is `xnkExternal_Destructure` |
| a block's tail value | the fn's `return`, pushed into each branch of a tail `if`/`match` |
| `let x = if .. / match ..` with statements in a branch | the declaration, then the statement with each branch assigning `x` |
| `if c { a } else { b }` of bare values | `xnkExternal_Ternary` |
| `match` | `xnkSwitchStmt`: literal, path and `a \| b` patterns are case values; `_` or a binding is the default. Guards and destructuring patterns are `xnkUnknown` |
| `for x in a..b`, `a..=b` | `xnkForeachStmt` over XLang's inclusive range `a .. b-1` / `a .. b` |
| `s[a..b]` | `xnkSliceExpr` |
| `loop` | `while true` |
| `S { a, b: 2 }` | constructor call with named arguments |
| `println!`, `format!`, `assert!`, `panic!`, ... | a call of `println!` etc. with the parsed arguments; format strings are left for the target, which knows the types |
| `vec![a, b]`, `[a, b]` | `xnkSequenceLiteral`; `vec![x; n]` and `[x; n]` are `vec::from_elem(x, n)`, the function the macro expands to |
| `&x`, `&T` | `x`, `T` |
| `&mut x`, `&mut T` | `addrof x`, pointer to `T` (a target that copies values writes a callee's changes back) |
| `Box<T>`, `Rc<T>`, `Arc<T>`, `RefCell<T>`, `Cell<T>`, `Cow<T>` | `T` |
| `Vec<T>`, `HashMap<K, V>`, other generic paths | `xnkGenericName` |
| `enum` whose variants carry data | `xnkSumTypeDecl` of `xnkSumVariant`s; a positional field is named by its index (`"0"`). An enum without data stays `xnkEnumDecl` |
| `match` | `xnkMatchStmt` of `xnkMatchArm`s, each with its pattern and guard. As a value (a tail, a `let` initialiser) each arm assigns or returns it |
| patterns | `_` → `xnkWildcardPattern`; a lowercase name → `xnkBindingPattern` (`x @ p` keeps `p`); a path, tuple-struct or struct pattern → `xnkVariantPattern` (an uppercase bare name is a path: a unit variant or a constant); `(a, b)` → `xnkTuplePattern`; `p \| q` → `xnkOrPattern`; a literal or `a..=b` is the expression itself. `&p`, `(p)` and `p: T` are `p` |
| `if let P = e`, `if let P = e && c` | a `match` with the `P` arm (guarded by `c`) and a `_` arm for the else; an `else if let` ends the `elif` chain |
| `while let P = e` | `while true { match e { P => body, _ => break } }` |
| `let P = e;` (P not a name), `let P = e else { ... };` | a `match` whose `P` arm holds the rest of the block; `let-else` adds a `_` arm with the else block |
| `e?` | `xnkPropagateExpr` |
| `type R<T> = ...` | `xnkTypeAlias` with its type parameters in `aliasGenericParams` |
| `#[test]` fns, `#[cfg(test)]` items | left out |

Not translated, each an `xnkUnknown` naming what was lost: a slice pattern,
a `..` before the last sub-pattern, struct update syntax (`..base`),
`break` with a value, `match` in other expression positions, item macros,
unions, `extern` blocks.
