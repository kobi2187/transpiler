package main

import (
	"encoding/json"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"unicode/utf8"
)

// Per-file state the converters read. A file is converted on one goroutine.
var (
	// localTypes: every type the file declares, by name, with its underlying
	// type expression, so `T{...}` can be told apart: a struct construction,
	// or a literal of a named slice or map type.
	localTypes = map[string]ast.Expr{}
	// iotaValue: the index of the const spec being converted, or -1 outside a
	// const block. `iota` reads it.
	iotaValue = -1
	// namedResults: the result names of each enclosing function that names
	// them; a bare `return` returns them.
	namedResults [][]string
)

type Statistics struct {
	Constructs           map[string]int
	CurrentFile          string
	contextStack         []string
	UnhandledTypes       map[string]int // Track types of unhandled nodes
	UnhandledSamples     []string       // Sample file locations
	AnonymousTypeCounter int            // Counter for generating unique names for anonymous types
}

func (s *Statistics) pushContext(ctx string) {
	s.contextStack = append(s.contextStack, ctx)
}

func (s *Statistics) popContext() {
	if len(s.contextStack) > 0 {
		s.contextStack = s.contextStack[:len(s.contextStack)-1]
	}
}

func (s *Statistics) getContext() string {
	if len(s.contextStack) == 0 {
		return ""
	}
	return strings.Join(s.contextStack, " > ")
}

// Map Go operators to XLang semantic operator names
var binaryOpMap = map[string]string{
	"+":   "add",
	"-":   "sub",
	"*":   "mul",
	"/":   "div",
	"%":   "mod",
	"&":   "bitand",
	"|":   "bitor",
	"^":   "bitxor",
	"<<":  "shl",
	">>":  "shr",
	"&^":  "bitandnot", // Go-specific: bit clear
	"==":  "eq",
	"!=":  "neq",
	"<":   "lt",
	"<=":  "le",
	">":   "gt",
	">=":  "ge",
	"&&":  "and",
	"||":  "or",
	"+=":  "adda",
	"-=":  "suba",
	"*=":  "mula",
	"/=":  "diva",
	"%=":  "moda",
	"&=":  "bitanda",
	"|=":  "bitora",
	"^=":  "bitxora",
	"<<=": "shla",
	">>=": "shra",
}

var unaryOpMap = map[string]string{
	"-":  "neg",
	"+":  "pos",
	"!":  "not",
	"^":  "bitnot", // Go uses ^ for bitwise NOT (unlike C which uses ~)
	"*":  "deref",
	"&":  "ref",
	"++": "postinc",  // Go's ++ is always post-increment (statement, not expr)
	"--": "postdec",  // Go's -- is always post-decrement (statement, not expr)
	"<-": "chanrecv", // Go channel receive operator
}

func normalizeBinaryOp(op string) string {
	if mapped, ok := binaryOpMap[op]; ok {
		return mapped
	}
	return op
}

func normalizeUnaryOp(op string) string {
	if mapped, ok := unaryOpMap[op]; ok {
		return mapped
	}
	return op
}

func main() {
	if len(os.Args) < 2 || len(os.Args) > 3 {
		fmt.Fprintln(os.Stderr, "Usage: go-xlang-parser FILE | DIR [OUTDIR]")
		os.Exit(2)
	}
	path := os.Args[1]
	stats := &Statistics{
		Constructs:           make(map[string]int),
		UnhandledTypes:       make(map[string]int),
		UnhandledSamples:     []string{},
		AnonymousTypeCounter: 0,
	}
	info, err := os.Stat(path)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	if !info.IsDir() {
		// one file: FILE.xljs beside it
		if err := processFile(path, strings.TrimSuffix(path, ".go")+".xljs", stats); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		fmt.Printf("Processed %s\n", path)
		printStatistics(stats)
		return
	}
	out := path
	if len(os.Args) == 3 {
		out = os.Args[2]
	}
	os.Exit(processDir(path, out, stats))
}

// skippedDir: hidden, dependency and build output directories, which a
// directory run does not enter (src/parsers/README.md).
func skippedDir(name string) bool {
	if strings.HasPrefix(name, ".") && name != "." && name != ".." {
		return true
	}
	switch name {
	case "node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__":
		return true
	}
	return false
}

// processDir converts every .go file under dir to out/REL.xljs. A file that
// fails is logged and counted; the rest go on. Returns the exit status.
func processDir(dir, out string, stats *Statistics) int {
	var files []string
	filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p != dir && skippedDir(d.Name()) {
				return filepath.SkipDir
			}
			return nil
		}
		if strings.HasSuffix(d.Name(), ".go") {
			files = append(files, p)
		}
		return nil
	})
	var failures []string
	for _, f := range files {
		rel, _ := filepath.Rel(dir, f)
		dest := filepath.Join(out, strings.TrimSuffix(rel, ".go")+".xljs")
		if err := processFile(f, dest, stats); err != nil {
			msg := rel + ": " + err.Error()
			fmt.Fprintln(os.Stderr, "FAIL "+msg)
			failures = append(failures, msg)
		}
	}
	fmt.Fprintf(os.Stderr, "%d files: %d converted, %d failed\n", len(files), len(files)-len(failures), len(failures))
	for _, m := range failures {
		fmt.Fprintln(os.Stderr, "  "+m)
	}
	if len(failures) > 0 {
		return 1
	}
	return 0
}

// processFile converts one file to dest. A parse error, or a panic in the
// converter, is returned as the file's failure.
func processFile(filename, dest string, stats *Statistics) (err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("converter crashed: %v", r)
		}
	}()
	stats.CurrentFile = filename
	stats.contextStack = []string{} // Reset context for new file

	fset := token.NewFileSet()
	node, err := parser.ParseFile(fset, filename, nil, parser.ParseComments)
	if err != nil {
		// "FILE:LINE:COL: msg" -> "parse error at LINE:COL: msg"
		return fmt.Errorf("parse error at %s", strings.TrimPrefix(err.Error(), filename+":"))
	}

	xlangAST := convertToXLang(node, stats)

	// Use encoder with SetEscapeHTML(false) to prevent escaping <, >, &
	var buf strings.Builder
	encoder := json.NewEncoder(&buf)
	encoder.SetEscapeHTML(false)
	encoder.SetIndent("", "  ")
	if err = encoder.Encode(xlangAST); err != nil {
		return err
	}
	if err = os.MkdirAll(filepath.Dir(dest), 0755); err != nil {
		return err
	}
	return os.WriteFile(dest, []byte(buf.String()), 0644)
}

func convertToXLang(node ast.Node, stats *Statistics) map[string]interface{} {
	// Check for untyped nil
	if node == nil {
		// Expected nil for optional AST fields (e.g., else clause, type annotation, etc.)
		return nil
	}

	// Check for typed nil (interface with type but nil value)
	// This must be checked BEFORE the node == nil check would short-circuit
	rv := reflect.ValueOf(node)
	if rv.Kind() == reflect.Ptr && rv.IsNil() {
		context := stats.getContext()
		if context == "" {
			context = "unknown"
		}
		fmt.Printf("WARNING: typed nil node in %s | context: %s | type: %T\n", stats.CurrentFile, context, node)
		return nil
	}

	switch n := node.(type) {
	// ========== File ==========
	case *ast.File:
		stats.Constructs["xnkFile"]++
		decls := []interface{}{}

		// Add imports
		for _, imp := range n.Imports {
			decls = append(decls, convertToXLang(imp, stats))
		}

		// Every type the file declares, before any use of one is converted
		localTypes = map[string]ast.Expr{}
		for _, decl := range n.Decls {
			if gd, ok := decl.(*ast.GenDecl); ok && gd.Tok == token.TYPE {
				for _, spec := range gd.Specs {
					ts := spec.(*ast.TypeSpec)
					localTypes[ts.Name.Name] = ts.Type
				}
			}
		}

		// Add declarations: a grouped `const (...)`, `var (...)` or
		// `type (...)` is one declaration per name
		for _, decl := range n.Decls {
			decls = append(decls, convertDecls(decl, stats)...)
		}

		return map[string]interface{}{
			"kind":        "xnkFile",
			"fileName":    filepath.Base(n.Name.Name + ".go"),
			"sourceLang":  "go",
			"moduleDecls": decls,
		}

	// ========== Import ==========
	case *ast.ImportSpec:
		stats.Constructs["xnkImport"]++
		path := strings.Trim(n.Path.Value, `"`)
		result := map[string]interface{}{
			"kind":        "xnkImport",
			"importPath":  path,
			"importAlias": nil,
		}
		if n.Name != nil {
			result["importAlias"] = n.Name.Name
		}
		return result

	// ========== Declarations ==========
	case *ast.GenDecl:
		// Handle based on token type
		switch n.Tok {
		case token.IMPORT:
			// Already handled in File case
			return nil
		case token.CONST:
			if len(n.Specs) > 0 {
				return convertValueSpec(n.Specs[0].(*ast.ValueSpec), true, stats)
			}
		case token.VAR:
			if len(n.Specs) > 0 {
				return convertValueSpec(n.Specs[0].(*ast.ValueSpec), false, stats)
			}
		case token.TYPE:
			if len(n.Specs) > 0 {
				return convertTypeSpec(n.Specs[0].(*ast.TypeSpec), stats)
			}
		}
		return nil

	case *ast.FuncDecl:
		if n.Recv != nil {
			// Method declaration
			stats.Constructs["xnkMethodDecl"]++
			return convertMethod(n, stats)
		} else {
			// Function declaration
			stats.Constructs["xnkFuncDecl"]++
			return convertFunc(n, stats)
		}

	// ========== Statements ==========
	case *ast.BlockStmt:
		stats.Constructs["xnkBlockStmt"]++
		stmts := []interface{}{}
		for _, stmt := range n.List {
			if ds, ok := stmt.(*ast.DeclStmt); ok {
				stmts = append(stmts, convertDecls(ds.Decl, stats)...)
				continue
			}
			converted := convertToXLang(stmt, stats)
			if converted != nil {
				stmts = append(stmts, converted)
			}
		}
		return map[string]interface{}{
			"kind":      "xnkBlockStmt",
			"blockBody": stmts,
		}

	case *ast.AssignStmt:
		stats.Constructs["xnkAsgn"]++
		if n.Tok == token.DEFINE {
			// Short variable declaration :=
			if len(n.Lhs) == 1 && len(n.Rhs) == 1 {
				if ident, ok := n.Lhs[0].(*ast.Ident); ok {
					return map[string]interface{}{
						"kind":        "xnkVarDecl",
						"declName":    ident.Name,
						"declType":    nil,
						"initializer": convertToXLang(n.Rhs[0], stats),
					}
				}
			}
			// `a, b := f()` and `a, b := x, y`: names declared from a tuple
			names := []interface{}{}
			for _, l := range n.Lhs {
				names = append(names, exprName(l))
			}
			return map[string]interface{}{
				"kind":              "xnkExternal_Destructure",
				"extDestructKind":   "tuple",
				"extDestructSource": tupleOf(n.Rhs, stats),
				"extDestructFields": []interface{}{},
				"extDestructVars":   names,
				"extDestructRest":   nil,
			}
		}
		// Compound assignment (`x += y`): XLang spells it as a binary
		// expression with the assigning operator, as the other parsers do
		if op, ok := compoundAssignOps[n.Tok]; ok && len(n.Lhs) == 1 && len(n.Rhs) == 1 {
			return map[string]interface{}{
				"kind":        "xnkBinaryExpr",
				"binaryOp":    op,
				"binaryLeft":  convertToXLang(n.Lhs[0], stats),
				"binaryRight": convertToXLang(n.Rhs[0], stats),
			}
		}
		// `a, b = b, a` and `x, err = f()`: every target, assigned at once
		if len(n.Lhs) > 1 {
			targets := []interface{}{}
			for _, l := range n.Lhs {
				targets = append(targets, convertToXLang(l, stats))
			}
			return map[string]interface{}{
				"kind":          "xnkTupleUnpacking",
				"unpackTargets": targets,
				"unpackExpr":    tupleOf(n.Rhs, stats),
			}
		}
		// Regular assignment
		if len(n.Lhs) > 0 && len(n.Rhs) > 0 {
			return map[string]interface{}{
				"kind":      "xnkAsgn",
				"asgnLeft":  convertToXLang(n.Lhs[0], stats),
				"asgnRight": convertToXLang(n.Rhs[0], stats),
			}
		}
		return nil

	case *ast.IfStmt:
		stats.Constructs["xnkIfStmt"]++

		// Collect elif branches
		elifBranches := []interface{}{}
		var elseBody interface{} = nil

		// Walk the else chain to collect elif branches
		current := n.Else
		for current != nil {
			if elseIf, ok := current.(*ast.IfStmt); ok && elseIf.Init != nil {
				// `else if x := f(); c`: its init runs only on this path, so the
				// rest of the chain nests under the else
				elseBody = map[string]interface{}{
					"kind":      "xnkBlockStmt",
					"blockBody": []interface{}{convertToXLang(elseIf, stats)},
				}
				break
			} else if ok {
				// This is an elif branch
				elifBranches = append(elifBranches, map[string]interface{}{
					"condition": convertToXLang(elseIf.Cond, stats),
					"body":      convertToXLang(elseIf.Body, stats),
				})
				current = elseIf.Else
			} else if blockStmt, ok := current.(*ast.BlockStmt); ok {
				// This is the final else block
				elseBody = convertToXLang(blockStmt, stats)
				break
			} else {
				// Shouldn't happen, but handle it
				elseBody = convertToXLang(current, stats)
				break
			}
		}

		return withInit(n.Init, map[string]interface{}{
			"kind":         "xnkIfStmt",
			"ifCondition":  convertToXLang(n.Cond, stats),
			"ifBody":       convertToXLang(n.Body, stats),
			"elifBranches": elifBranches,
			"elseBody":     elseBody,
		}, stats)

	case *ast.ForStmt:
		if n.Init == nil && n.Post == nil {
			// While-style loop
			stats.Constructs["xnkWhileStmt"]++
			cond := convertToXLang(n.Cond, stats)
			if cond == nil {
				// Infinite loop: for { }
				cond = map[string]interface{}{
					"kind":      "xnkBoolLit",
					"boolValue": true,
				}
			}
			return map[string]interface{}{
				"kind":           "xnkWhileStmt",
				"whileCondition": cond,
				"whileBody":      convertToXLang(n.Body, stats),
			}
		} else {
			// C-style for loop
			stats.Constructs["xnkExternal_ForStmt"]++
			return map[string]interface{}{
				"kind":            "xnkExternal_ForStmt",
				"extForInit":      convertToXLang(n.Init, stats),
				"extForCond":      convertToXLang(n.Cond, stats),
				"extForIncrement": convertToXLang(n.Post, stats),
				"extForBody":      convertToXLang(n.Body, stats),
			}
		}

	case *ast.RangeStmt:
		stats.Constructs["xnkForeachStmt"]++
		// The loop variable is always the (key, value) pair Go ranges over —
		// (index, element) for a slice, (key, value) for a map, (byte index,
		// rune) for a string — with `_` for the one not named. `range n` over
		// an int has a key only.
		blank := map[string]interface{}{"kind": "xnkIdentifier", "identName": "_"}
		key := convertToXLang(n.Key, stats)
		if key == nil {
			key = blank
		}
		value := convertToXLang(n.Value, stats)
		if value == nil {
			value = blank
		}
		return map[string]interface{}{
			"kind":        "xnkForeachStmt",
			"foreachVar":  map[string]interface{}{"kind": "xnkTupleExpr", "elements": []interface{}{key, value}},
			"foreachIter": convertToXLang(n.X, stats),
			"foreachBody": convertToXLang(n.Body, stats),
		}

	case *ast.ReturnStmt:
		stats.Constructs["xnkReturnStmt"]++
		var returnExpr interface{} = nil
		if len(n.Results) == 0 && len(namedResults) > 0 && len(namedResults[len(namedResults)-1]) > 0 {
			// a bare `return` in a function with named results returns them
			names := namedResults[len(namedResults)-1]
			idents := []interface{}{}
			for _, nm := range names {
				idents = append(idents, map[string]interface{}{"kind": "xnkIdentifier", "identName": nm})
			}
			if len(idents) == 1 {
				returnExpr = idents[0]
			} else {
				returnExpr = map[string]interface{}{"kind": "xnkTupleExpr", "elements": idents}
			}
		}
		if len(n.Results) > 0 {
			if len(n.Results) == 1 {
				returnExpr = convertToXLang(n.Results[0], stats)
			} else {
				// Multiple return values - use tuple
				elements := []interface{}{}
				for _, result := range n.Results {
					elements = append(elements, convertToXLang(result, stats))
				}
				returnExpr = map[string]interface{}{
					"kind":     "xnkTupleExpr",
					"elements": elements,
				}
			}
		}
		return map[string]interface{}{
			"kind":       "xnkReturnStmt",
			"returnExpr": returnExpr,
		}

	case *ast.SwitchStmt:
		cases := []interface{}{}
		if n.Body != nil {
			for _, stmt := range n.Body.List {
				if caseClause, ok := stmt.(*ast.CaseClause); ok {
					cases = append(cases, convertCaseClause(caseClause, stats))
				}
			}
		}

		// Check if this is a tagless switch (switch without expression)
		if n.Tag == nil {
			stats.Constructs["xnkExternal_GoTaglessSwitch"]++
			return withInit(n.Init, map[string]interface{}{
				"kind":                    "xnkExternal_GoTaglessSwitch",
				"extGoTaglessSwitchCases": cases,
			}, stats)
		}

		// Regular switch with expression
		stats.Constructs["xnkSwitchStmt"]++
		return withInit(n.Init, map[string]interface{}{
			"kind":        "xnkSwitchStmt",
			"switchExpr":  convertToXLang(n.Tag, stats),
			"switchCases": cases,
		}, stats)

	case *ast.DeferStmt:
		// Go's defer runs at function exit, last first, with its arguments
		// evaluated where the defer stands: not a scope-exit xnkDeferStmt
		stats.Constructs["xnkExternal_GoDefer"]++
		return map[string]interface{}{
			"kind":           "xnkExternal_GoDefer",
			"extGoDeferCall": convertToXLang(n.Call, stats),
		}

	case *ast.GoStmt:
		stats.Constructs["xnkExternal_Goroutine"]++
		return map[string]interface{}{
			"kind":             "xnkExternal_Goroutine",
			"extGoroutineCall": convertToXLang(n.Call, stats),
		}

	case *ast.ExprStmt:
		// Expression as statement
		return convertToXLang(n.X, stats)

	case *ast.BranchStmt:
		// `break Outer` / `continue Outer` name the statement they leave
		var label interface{} = nil
		if n.Label != nil {
			label = n.Label.Name
		}
		switch n.Tok {
		case token.BREAK:
			stats.Constructs["xnkBreakStmt"]++
			return map[string]interface{}{
				"kind":  "xnkBreakStmt",
				"label": label,
			}
		case token.CONTINUE:
			stats.Constructs["xnkContinueStmt"]++
			return map[string]interface{}{
				"kind":  "xnkContinueStmt",
				"label": label,
			}
		case token.GOTO:
			stats.Constructs["xnkGotoStmt"]++
			label := ""
			if n.Label != nil {
				label = n.Label.Name
			}
			return map[string]interface{}{
				"kind":      "xnkGotoStmt",
				"gotoLabel": label,
			}
		}
		return nil

	case *ast.LabeledStmt:
		stats.Constructs["xnkLabeledStmt"]++
		return map[string]interface{}{
			"kind":        "xnkLabeledStmt",
			"labelName":   n.Label.Name,
			"labeledStmt": convertToXLang(n.Stmt, stats),
		}

	case *ast.EmptyStmt:
		stats.Constructs["xnkEmptyStmt"]++
		return map[string]interface{}{
			"kind": "xnkEmptyStmt",
		}

	case *ast.IncDecStmt:
		// Convert to unary expression (Go's ++ and -- are statements, always post)
		stats.Constructs["xnkUnaryExpr"]++
		op := "postinc"
		if n.Tok == token.DEC {
			op = "postdec"
		}
		return map[string]interface{}{
			"kind":         "xnkUnaryExpr",
			"unaryOp":      op,
			"unaryOperand": convertToXLang(n.X, stats),
		}

	// ========== Expressions ==========
	case *ast.Ident:
		stats.Constructs["xnkIdentifier"]++
		if n.Name == "iota" && iotaValue >= 0 {
			return map[string]interface{}{"kind": "xnkIntLit", "literalValue": strconv.Itoa(iotaValue)}
		}
		// the predeclared constants, unless the file declares the name itself
		// (go/parser resolves file-level names; a predeclared one has no Obj)
		if n.Obj == nil {
			switch n.Name {
			case "nil":
				return map[string]interface{}{"kind": "xnkNilLit"}
			case "true", "false":
				return map[string]interface{}{"kind": "xnkBoolLit", "boolValue": n.Name == "true"}
			}
		}
		return map[string]interface{}{
			"kind":      "xnkIdentifier",
			"identName": n.Name,
		}

	case *ast.BasicLit:
		switch n.Kind {
		case token.INT:
			stats.Constructs["xnkIntLit"]++
			return map[string]interface{}{
				"kind":         "xnkIntLit",
				"literalValue": n.Value,
			}
		case token.FLOAT:
			stats.Constructs["xnkFloatLit"]++
			return map[string]interface{}{
				"kind":         "xnkFloatLit",
				"literalValue": n.Value,
			}
		case token.STRING:
			stats.Constructs["xnkStringLit"]++
			// the string's value, escapes decoded and raw `...` quotes gone
			v, err := strconv.Unquote(n.Value)
			if err != nil {
				v = strings.Trim(n.Value, "`\"")
			}
			if !utf8.ValidString(v) {
				// JSON text is UTF-8: a literal of arbitrary bytes (`"\xff"`)
				// would arrive with each bad byte replaced by U+FFFD. Its
				// bytes go across instead, as `string([]byte{...})`.
				elems := []interface{}{}
				for i := 0; i < len(v); i++ {
					elems = append(elems, map[string]interface{}{
						"kind": "xnkIntLit", "literalValue": strconv.Itoa(int(v[i]))})
				}
				return map[string]interface{}{
					"kind":   "xnkCallExpr",
					"callee": map[string]interface{}{"kind": "xnkIdentifier", "identName": "string"},
					"args": []interface{}{map[string]interface{}{
						"kind":     "xnkSequenceLiteral",
						"elements": elems,
						"collectionType": map[string]interface{}{
							"kind":        "xnkArrayType",
							"elementType": map[string]interface{}{"kind": "xnkNamedType", "typeName": "byte"},
						},
					}},
				}
			}
			return map[string]interface{}{
				"kind":         "xnkStringLit",
				"literalValue": v,
			}
		case token.CHAR:
			stats.Constructs["xnkCharLit"]++
			// a rune literal's character, escapes decoded (`'\n'` is a newline)
			v := strings.Trim(n.Value, "'")
			if r, _, _, err := strconv.UnquoteChar(v, '\''); err == nil {
				v = string(r)
			}
			return map[string]interface{}{
				"kind":         "xnkCharLit",
				"literalValue": v,
			}
		}
		return nil

	case *ast.BinaryExpr:
		stats.Constructs["xnkBinaryExpr"]++
		return map[string]interface{}{
			"kind":        "xnkBinaryExpr",
			"binaryLeft":  convertToXLang(n.X, stats),
			"binaryOp":    normalizeBinaryOp(n.Op.String()),
			"binaryRight": convertToXLang(n.Y, stats),
		}

	case *ast.UnaryExpr:
		if n.Op == token.AND {
			// Address-of operator
			stats.Constructs["xnkRefExpr"]++
			return map[string]interface{}{
				"kind":    "xnkRefExpr",
				"refExpr": convertToXLang(n.X, stats),
			}
		}
		stats.Constructs["xnkUnaryExpr"]++
		return map[string]interface{}{
			"kind":         "xnkUnaryExpr",
			"unaryOp":      normalizeUnaryOp(n.Op.String()),
			"unaryOperand": convertToXLang(n.X, stats),
		}

	case *ast.CallExpr:
		stats.Constructs["xnkCallExpr"]++
		args := []interface{}{}
		for i, arg := range n.Args {
			a := convertToXLang(arg, stats)
			if i == len(n.Args)-1 && n.Ellipsis.IsValid() {
				// `f(xs...)`: the last argument is spread over the variadic
				a = map[string]interface{}{
					"kind":         "xnkUnaryExpr",
					"unaryOp":      "spread",
					"unaryOperand": a,
				}
			}
			args = append(args, a)
		}
		return map[string]interface{}{
			"kind":   "xnkCallExpr",
			"callee": convertToXLang(n.Fun, stats),
			"args":   args,
		}

	case *ast.SelectorExpr:
		stats.Constructs["xnkMemberAccessExpr"]++
		return map[string]interface{}{
			"kind":       "xnkMemberAccessExpr",
			"memberExpr": convertToXLang(n.X, stats),
			"memberName": n.Sel.Name,
		}

	case *ast.IndexExpr:
		stats.Constructs["xnkIndexExpr"]++
		return map[string]interface{}{
			"kind":      "xnkIndexExpr",
			"indexExpr": convertToXLang(n.X, stats),
			"indexArgs": []interface{}{convertToXLang(n.Index, stats)},
		}

	case *ast.IndexListExpr:
		// Multiple indices for generics: Map[K, V]
		stats.Constructs["xnkIndexExpr"]++
		indices := []interface{}{}
		for _, idx := range n.Indices {
			indices = append(indices, convertToXLang(idx, stats))
		}
		return map[string]interface{}{
			"kind":      "xnkIndexExpr",
			"indexExpr": convertToXLang(n.X, stats),
			"indexArgs": indices,
		}

	case *ast.SliceExpr:
		stats.Constructs["xnkSliceExpr"]++
		return map[string]interface{}{
			"kind":       "xnkSliceExpr",
			"sliceExpr":  convertToXLang(n.X, stats),
			"sliceStart": convertToXLang(n.Low, stats),
			"sliceEnd":   convertToXLang(n.High, stats),
			"sliceStep":  nil,
		}

	case *ast.CompositeLit:
		return convertCompositeLit(n, nil, stats)

	case *ast.FuncLit:
		stats.Constructs["xnkLambdaExpr"]++
		return map[string]interface{}{
			"kind":             "xnkLambdaExpr",
			"lambdaParams":     convertParams(n.Type.Params, stats),
			"lambdaReturnType": convertReturnType(n.Type.Results, stats),
			"lambdaBody":       convertBody(n.Body, n.Type.Results, stats),
		}

	case *ast.TypeAssertExpr:
		stats.Constructs["xnkTypeAssertion"]++
		return map[string]interface{}{
			"kind":       "xnkTypeAssertion",
			"assertExpr": convertToXLang(n.X, stats),
			"assertType": convertType(n.Type, stats),
		}

	case *ast.StarExpr:
		// Could be pointer dereference or pointer type
		stats.Constructs["xnkUnaryExpr(*)"]++
		return map[string]interface{}{
			"kind":         "xnkUnaryExpr",
			"unaryOp":      normalizeUnaryOp("*"),
			"unaryOperand": convertToXLang(n.X, stats),
		}

	case *ast.ParenExpr:
		// Transparent - just return inner expression
		return convertToXLang(n.X, stats)

	case *ast.KeyValueExpr:
		// Struct field initializer: key: value
		stats.Constructs["xnkAsgn"]++
		return map[string]interface{}{
			"kind":      "xnkAsgn",
			"asgnLeft":  convertToXLang(n.Key, stats),
			"asgnRight": convertToXLang(n.Value, stats),
		}

	case *ast.DeclStmt:
		// Declaration statement inside function (var x = ...)
		return convertToXLang(n.Decl, stats)

	case *ast.SelectStmt:
		// Channel select statement
		stats.Constructs["xnkExternal_GoSelect"]++
		cases := []interface{}{}
		if n.Body != nil {
			for _, stmt := range n.Body.List {
				if commClause, ok := stmt.(*ast.CommClause); ok {
					cases = append(cases, convertCommClause(commClause, stats))
				}
			}
		}
		return map[string]interface{}{
			"kind":           "xnkExternal_GoSelect",
			"extSelectCases": cases,
		}

	case *ast.CommClause:
		// Communication clause in select (handled by convertCommClause)
		return convertCommClause(n, stats)

	case *ast.SendStmt:
		// Channel send: ch <- value
		stats.Constructs["xnkExternal_GoChannelSend"]++
		return map[string]interface{}{
			"kind":           "xnkExternal_GoChannelSend",
			"extSendChannel": convertToXLang(n.Chan, stats),
			"extSendValue":   convertToXLang(n.Value, stats),
		}

	case *ast.TypeSwitchStmt:
		// Type switch: switch x.(type) { }
		stats.Constructs["xnkExternal_GoTypeSwitch"]++
		cases := []interface{}{}
		if n.Body != nil {
			for _, stmt := range n.Body.List {
				if caseClause, ok := stmt.(*ast.CaseClause); ok {
					cases = append(cases, convertTypeSwitchCase(caseClause, stats))
				}
			}
		}
		// Extract the expression being switched on
		var switchExpr interface{} = nil
		bind := ""
		if n.Assign != nil {
			if exprStmt, ok := n.Assign.(*ast.ExprStmt); ok {
				if typeAssert, ok := exprStmt.X.(*ast.TypeAssertExpr); ok {
					switchExpr = convertToXLang(typeAssert.X, stats)
				}
			} else if assignStmt, ok := n.Assign.(*ast.AssignStmt); ok {
				if len(assignStmt.Rhs) > 0 {
					if typeAssert, ok := assignStmt.Rhs[0].(*ast.TypeAssertExpr); ok {
						switchExpr = convertToXLang(typeAssert.X, stats)
					}
				}
				// `switch v := x.(type)`: v is x as each case's type
				if len(assignStmt.Lhs) == 1 {
					if id, ok := assignStmt.Lhs[0].(*ast.Ident); ok && id.Name != "_" {
						bind = id.Name
					}
				}
			}
		}
		return withInit(n.Init, map[string]interface{}{
			"kind":                 "xnkExternal_GoTypeSwitch",
			"extGoTypeSwitchExpr":  switchExpr,
			"extGoTypeSwitchBind":  bind,
			"extGoTypeSwitchCases": cases,
		}, stats)

	case *ast.ChanType:
		// Channel type: chan T, <-chan T, chan<- T
		stats.Constructs["xnkExternal_GoChanType"]++
		dir := "both"
		if n.Dir == ast.RECV {
			dir = "recv"
		} else if n.Dir == ast.SEND {
			dir = "send"
		}
		return map[string]interface{}{
			"kind":            "xnkExternal_GoChanType",
			"extChanElemType": convertType(n.Value, stats),
			"extChanDir":      dir,
		}

	case *ast.Ellipsis:
		// Variadic ... in function params or slice expansion
		stats.Constructs["xnkExternal_GoVariadic"]++
		return map[string]interface{}{
			"kind":                "xnkExternal_GoVariadic",
			"extVariadicElemType": convertType(n.Elt, stats),
		}

	case *ast.FuncType:
		// Function type (used as type, not declaration)
		stats.Constructs["xnkFuncType"]++
		return map[string]interface{}{
			"kind":       "xnkFuncType",
			"funcParams": convertParams(n.Params, stats),
			"funcReturnType": convertReturnType(n.Results, stats),
		}

	case *ast.InterfaceType:
		// Interface type (used inline, not as declaration)
		members := []interface{}{}
		if n.Methods != nil {
			for _, method := range n.Methods.List {
				if len(method.Names) > 0 {
					if funcType, ok := method.Type.(*ast.FuncType); ok {
						members = append(members, map[string]interface{}{
							"kind":        "xnkMethodDecl",
							"methodName":  method.Names[0].Name,
							"mparams":     convertParams(funcType.Params, stats),
							"mreturnType": convertReturnType(funcType.Results, stats),
							"mbody":       nil,
						})
					}
				}
			}
		}

		// Check if this is an empty interface (interface{})
		if len(members) == 0 {
			stats.Constructs["xnkExternal_GoEmptyInterfaceType"]++
			return map[string]interface{}{
				"kind": "xnkExternal_GoEmptyInterfaceType",
			}
		} else {
			// Non-empty inline interface: generate an inline interface type
			// This represents an anonymous interface type used inline
			stats.Constructs["xnkInlineInterface"]++
			return map[string]interface{}{
				"kind":    "xnkInlineInterface",
				"members": members,
			}
		}

	case *ast.StructType:
		// Struct type (used inline, not as declaration)
		members := []interface{}{}
		if n.Fields != nil {
			for _, field := range n.Fields.List {
				fieldType := convertType(field.Type, stats)
				if len(field.Names) == 0 {
					members = append(members, map[string]interface{}{
						"kind":             "xnkFieldDecl",
						"fieldName":        "",
						"fieldType":        fieldType,
						"fieldInitializer": nil,
					})
				} else {
					for _, name := range field.Names {
						members = append(members, map[string]interface{}{
							"kind":             "xnkFieldDecl",
							"fieldName":        name.Name,
							"fieldType":        fieldType,
							"fieldInitializer": nil,
						})
					}
				}
			}
		}

		// Check if this is an empty struct (struct{})
		if len(members) == 0 {
			stats.Constructs["xnkExternal_GoEmptyStructType"]++
			return map[string]interface{}{
				"kind": "xnkExternal_GoEmptyStructType",
			}
		} else {
			// Non-empty inline struct: generate an inline struct type
			// This represents an anonymous struct type used inline
			stats.Constructs["xnkInlineStruct"]++
			return map[string]interface{}{
				"kind":    "xnkInlineStruct",
				"members": members,
			}
		}

	case *ast.ArrayType:
		// Array/slice type in expression context (e.g., []byte("hello"))
		stats.Constructs["xnkArrayType"]++
		return map[string]interface{}{
			"kind":        "xnkArrayType",
			"elementType": convertType(n.Elt, stats),
			"arraySize":   convertToXLang(n.Len, stats),
		}

	case *ast.MapType:
		// Map type in expression context
		stats.Constructs["xnkMapType"]++
		return map[string]interface{}{
			"kind":      "xnkMapType",
			"keyType":   convertType(n.Key, stats),
			"valueType": convertType(n.Value, stats),
		}

	case nil:
		return nil

	default:
		stats.Constructs["Unhandled"]++
		typeName := fmt.Sprintf("%T", n)
		stats.UnhandledTypes[typeName]++
		if len(stats.UnhandledSamples) < 10 {
			stats.UnhandledSamples = append(stats.UnhandledSamples, fmt.Sprintf("%s: %s", stats.CurrentFile, typeName))
		}
		return map[string]interface{}{
			"kind":       "xnkUnknown",
			"syntaxKind": typeName,
		}
	}

	return nil
}

// withInit puts the init statement of `if init; c` or `switch init; x` ahead
// of the statement, in a block of their own.
func withInit(init ast.Stmt, node map[string]interface{}, stats *Statistics) map[string]interface{} {
	if init == nil {
		return node
	}
	return map[string]interface{}{
		"kind":      "xnkBlockStmt",
		"blockBody": []interface{}{convertToXLang(init, stats), node},
	}
}

func convertFunc(n *ast.FuncDecl, stats *Statistics) map[string]interface{} {
	stats.pushContext(fmt.Sprintf("func %s", n.Name.Name))
	defer stats.popContext()

	// In Go, functions starting with uppercase are exported (public)
	visibility := "private"
	if len(n.Name.Name) > 0 && n.Name.Name[0] >= 'A' && n.Name.Name[0] <= 'Z' {
		visibility = "public"
	}

	// Handle nil body (function declarations without implementation, like in builtin.go)
	var body interface{} = nil
	if n.Body != nil {
		body = convertBody(n.Body, n.Type.Results, stats)
	}

	return map[string]interface{}{
		"kind":           "xnkFuncDecl",
		"funcName":       n.Name.Name,
		"params":         convertParams(n.Type.Params, stats),
		"returnType":     convertReturnType(n.Type.Results, stats),
		"body":           body,
		"isAsync":        false,
		"funcIsStatic":   true, // Go functions are always "static" (no implicit receiver)
		"funcVisibility": visibility,
	}
}

func convertMethod(n *ast.FuncDecl, stats *Statistics) map[string]interface{} {
	stats.pushContext(fmt.Sprintf("method %s", n.Name.Name))
	defer stats.popContext()

	receiver := convertParams(n.Recv, stats)
	var receiverNode interface{} = nil
	if len(receiver) > 0 {
		receiverNode = receiver[0]
	}

	// Handle nil body (method declarations without implementation)
	var body interface{} = nil
	if n.Body != nil {
		body = convertBody(n.Body, n.Type.Results, stats)
	}

	return map[string]interface{}{
		"kind":          "xnkMethodDecl",
		"receiver":      receiverNode,
		"methodName":    n.Name.Name,
		"mparams":       convertParams(n.Type.Params, stats),
		"mreturnType":   convertReturnType(n.Type.Results, stats),
		"mbody":         body,
		"methodIsAsync": false,
	}
}

func convertParams(fields *ast.FieldList, stats *Statistics) []interface{} {
	if fields == nil {
		return []interface{}{}
	}

	params := []interface{}{}
	for _, field := range fields.List {
		fieldType := convertType(field.Type, stats)
		if len(field.Names) == 0 {
			// Unnamed parameter
			params = append(params, map[string]interface{}{
				"kind":         "xnkParameter",
				"paramName":    "",
				"paramType":    fieldType,
				"defaultValue": nil,
			})
		} else {
			for _, name := range field.Names {
				params = append(params, map[string]interface{}{
					"kind":         "xnkParameter",
					"paramName":    name.Name,
					"paramType":    fieldType,
					"defaultValue": nil,
				})
			}
		}
	}
	return params
}

func convertReturnType(fields *ast.FieldList, stats *Statistics) interface{} {
	if fields == nil || len(fields.List) == 0 {
		return nil
	}

	if len(fields.List) == 1 && len(fields.List[0].Names) == 0 {
		// Single unnamed return
		return convertType(fields.List[0].Type, stats)
	}

	// One named result is its type; several results are a tuple type whose
	// elements are parameters, carrying each result's name when it has one
	results := convertParams(fields, stats)
	if len(results) == 1 {
		return results[0].(map[string]interface{})["paramType"]
	}
	return map[string]interface{}{
		"kind":              "xnkTupleType",
		"tupleTypeElements": results,
	}
}

func convertType(typ ast.Expr, stats *Statistics) interface{} {
	if typ == nil {
		return nil
	}

	switch t := typ.(type) {
	case *ast.Ident:
		return map[string]interface{}{
			"kind":     "xnkNamedType",
			"typeName": t.Name,
		}
	case *ast.StarExpr:
		return map[string]interface{}{
			"kind":         "xnkPointerType",
			"referentType": convertType(t.X, stats),
		}
	case *ast.ArrayType:
		return map[string]interface{}{
			"kind":        "xnkArrayType",
			"elementType": convertType(t.Elt, stats),
			"arraySize":   convertToXLang(t.Len, stats),
		}
	case *ast.MapType:
		return map[string]interface{}{
			"kind":      "xnkMapType",
			"keyType":   convertType(t.Key, stats),
			"valueType": convertType(t.Value, stats),
		}
	case *ast.SelectorExpr:
		return map[string]interface{}{
			"kind":     "xnkNamedType",
			"typeName": fmt.Sprintf("%v.%v", t.X, t.Sel),
		}
	case *ast.ParenExpr:
		return convertType(t.X, stats)
	case *ast.Ellipsis, *ast.FuncType, *ast.ChanType, *ast.InterfaceType, *ast.StructType:
		return convertToXLang(t, stats)
	case *ast.IndexExpr:
		// a generic instantiation: List[int]
		return map[string]interface{}{
			"kind":            "xnkGenericType",
			"genericTypeName": fmt.Sprintf("%v", t.X),
			"genericBase":     nil,
			"genericArgs":     []interface{}{convertType(t.Index, stats)},
		}
	case *ast.IndexListExpr:
		args := []interface{}{}
		for _, a := range t.Indices {
			args = append(args, convertType(a, stats))
		}
		return map[string]interface{}{
			"kind":            "xnkGenericType",
			"genericTypeName": fmt.Sprintf("%v", t.X),
			"genericBase":     nil,
			"genericArgs":     args,
		}
	default:
		return map[string]interface{}{
			"kind":     "xnkNamedType",
			"typeName": fmt.Sprintf("%v", t),
		}
	}
}

func convertValueSpec(spec *ast.ValueSpec, isConst bool, stats *Statistics) map[string]interface{} {
	kind := "xnkVarDecl"
	if isConst {
		kind = "xnkConstDecl"
		stats.Constructs["xnkConstDecl"]++
	} else {
		stats.Constructs["xnkVarDecl"]++
	}

	name := ""
	if len(spec.Names) > 0 {
		name = spec.Names[0].Name
	}

	var initializer interface{} = nil
	if len(spec.Values) > 0 {
		initializer = convertToXLang(spec.Values[0], stats)
	}

	return map[string]interface{}{
		"kind":        kind,
		"declName":    name,
		"declType":    convertType(spec.Type, stats),
		"initializer": initializer,
	}
}

func convertTypeSpec(spec *ast.TypeSpec, stats *Statistics) map[string]interface{} {
	switch t := spec.Type.(type) {
	case *ast.StructType:
		stats.Constructs["xnkStructDecl"]++
		members := []interface{}{}
		if t.Fields != nil {
			for _, field := range t.Fields.List {
				fieldType := convertType(field.Type, stats)
				if len(field.Names) == 0 {
					// Anonymous/embedded field
					members = append(members, map[string]interface{}{
						"kind":             "xnkFieldDecl",
						"fieldName":        "",
						"fieldType":        fieldType,
						"fieldInitializer": nil,
					})
				} else {
					for _, name := range field.Names {
						members = append(members, map[string]interface{}{
							"kind":             "xnkFieldDecl",
							"fieldName":        name.Name,
							"fieldType":        fieldType,
							"fieldInitializer": nil,
						})
					}
				}
			}
		}
		return map[string]interface{}{
			"kind":         "xnkStructDecl",
			"typeNameDecl": spec.Name.Name,
			"baseTypes":    []interface{}{},
			"members":      members,
		}

	case *ast.InterfaceType:
		stats.Constructs["xnkInterfaceDecl"]++
		members := []interface{}{}
		if t.Methods != nil {
			for _, method := range t.Methods.List {
				if len(method.Names) > 0 {
					// Method signature
					if funcType, ok := method.Type.(*ast.FuncType); ok {
						members = append(members, map[string]interface{}{
							"kind":          "xnkMethodDecl",
							"methodName":    method.Names[0].Name,
							"mparams":       convertParams(funcType.Params, stats),
							"mreturnType":   convertReturnType(funcType.Results, stats),
							"mbody":         nil,
							"methodIsAsync": false,
						})
					}
				} else {
					// Embedded interface
					// Add to baseTypes instead
				}
			}
		}
		return map[string]interface{}{
			"kind":         "xnkInterfaceDecl",
			"typeNameDecl": spec.Name.Name,
			"baseTypes":    []interface{}{},
			"members":      members,
		}

	default:
		// Type alias
		stats.Constructs["xnkTypeAlias"]++
		return map[string]interface{}{
			"kind":        "xnkTypeAlias",
			"aliasName":   spec.Name.Name,
			"aliasTarget": convertType(spec.Type, stats),
		}
	}
}

// convertDecls converts one declaration to every XLang declaration it holds:
// a grouped `const (...)`, `var (...)` or `type (...)` holds one per name,
// and `var a, b = 1, 2` one per name too. In a const group a spec without
// values repeats the previous spec's, with `iota` at its own index.
func convertDecls(decl ast.Decl, stats *Statistics) []interface{} {
	gd, ok := decl.(*ast.GenDecl)
	if !ok {
		if c := convertToXLang(decl, stats); c != nil {
			return []interface{}{c}
		}
		return nil
	}
	out := []interface{}{}
	switch gd.Tok {
	case token.IMPORT:
		return nil
	case token.CONST:
		var lastValues []ast.Expr
		var lastType ast.Expr
		for i, spec := range gd.Specs {
			vs := spec.(*ast.ValueSpec)
			values, typ := vs.Values, vs.Type
			if len(values) == 0 {
				values, typ = lastValues, lastType
			} else {
				lastValues, lastType = values, typ
			}
			iotaValue = i
			out = append(out, convertValueSpecs(vs.Names, typ, values, true, stats)...)
		}
		iotaValue = -1
	case token.VAR:
		for _, spec := range gd.Specs {
			vs := spec.(*ast.ValueSpec)
			out = append(out, convertValueSpecs(vs.Names, vs.Type, vs.Values, false, stats)...)
		}
	case token.TYPE:
		for _, spec := range gd.Specs {
			out = append(out, convertTypeSpec(spec.(*ast.TypeSpec), stats))
		}
	}
	return out
}

// convertValueSpecs: one declaration per name. `var a, b = f()` (one value,
// several names) is a destructure of f's results.
func convertValueSpecs(names []*ast.Ident, typ ast.Expr, values []ast.Expr, isConst bool, stats *Statistics) []interface{} {
	kind := "xnkVarDecl"
	if isConst {
		kind = "xnkConstDecl"
	}
	stats.Constructs[kind]++
	if len(values) == 1 && len(names) > 1 {
		vars := []interface{}{}
		for _, nm := range names {
			vars = append(vars, nm.Name)
		}
		return []interface{}{map[string]interface{}{
			"kind":              "xnkExternal_Destructure",
			"extDestructKind":   "tuple",
			"extDestructSource": convertToXLang(values[0], stats),
			"extDestructFields": []interface{}{},
			"extDestructVars":   vars,
			"extDestructRest":   nil,
		}}
	}
	out := []interface{}{}
	for i, nm := range names {
		var init interface{} = nil
		if i < len(values) {
			init = convertExprWithType(values[i], typ, stats)
		}
		out = append(out, map[string]interface{}{
			"kind":        kind,
			"declName":    nm.Name,
			"declType":    convertType(typ, stats),
			"initializer": init,
		})
	}
	return out
}

// convertExprWithType converts an expression whose type the context gives:
// a composite literal may then leave its own type out.
func convertExprWithType(e ast.Expr, implied ast.Expr, stats *Statistics) interface{} {
	if cl, ok := e.(*ast.CompositeLit); ok {
		return convertCompositeLit(cl, implied, stats)
	}
	if c := convertToXLang(e, stats); c != nil {
		return c
	}
	return nil
}

// convertBody converts a function body. Named results are declared at its
// top (Go zero-initializes them) and returned by a bare `return`.
func convertBody(body *ast.BlockStmt, results *ast.FieldList, stats *Statistics) interface{} {
	names := []string{}
	decls := []interface{}{}
	if results != nil {
		for _, f := range results.List {
			for _, nm := range f.Names {
				names = append(names, nm.Name)
				decls = append(decls, map[string]interface{}{
					"kind":        "xnkVarDecl",
					"declName":    nm.Name,
					"declType":    convertType(f.Type, stats),
					"initializer": nil,
				})
			}
		}
	}
	namedResults = append(namedResults, names)
	converted := convertToXLang(body, stats)
	namedResults = namedResults[:len(namedResults)-1]
	if len(decls) > 0 && converted != nil {
		stmts := converted["blockBody"].([]interface{})
		converted["blockBody"] = append(decls, stmts...)
	}
	return converted
}

// tupleOf: one expression as itself, several as a tuple.
func tupleOf(es []ast.Expr, stats *Statistics) interface{} {
	if len(es) == 1 {
		return convertToXLang(es[0], stats)
	}
	elems := []interface{}{}
	for _, e := range es {
		elems = append(elems, convertToXLang(e, stats))
	}
	return map[string]interface{}{"kind": "xnkTupleExpr", "elements": elems}
}

// exprName: an assignment target's name (`_` for anything but a name).
func exprName(e ast.Expr) string {
	if id, ok := e.(*ast.Ident); ok {
		return id.Name
	}
	return "_"
}

// underlying follows local named types to the type they are defined as.
func underlying(t ast.Expr) ast.Expr {
	for i := 0; i < 16; i++ {
		id, ok := t.(*ast.Ident)
		if !ok {
			return t
		}
		u, ok := localTypes[id.Name]
		if !ok {
			return t
		}
		t = u
	}
	return t
}

// convertCompositeLit converts `T{...}`. `implied` is the type the context
// gives an element whose literal leaves its type out (`[]Point{{1, 2}}`).
//   - a slice or array type: a sequence or array literal carrying its type
//   - a map type: a map literal carrying its type
//   - anything else (a struct, local or imported): a construction, its
//     `field: value` elements as named arguments
func convertCompositeLit(n *ast.CompositeLit, implied ast.Expr, stats *Statistics) map[string]interface{} {
	typ := n.Type
	if typ == nil {
		typ = implied
	}
	if star, ok := typ.(*ast.StarExpr); ok && n.Type == nil {
		typ = star.X // `[]*T{{...}}`: each element is `&T{...}`
	}
	switch u := underlying(typ).(type) {
	case *ast.ArrayType:
		elems := []interface{}{}
		for _, e := range n.Elts {
			if kv, ok := e.(*ast.KeyValueExpr); ok {
				// `[N]T{i: v}`: an indexed element; the value's type is still T
				elems = append(elems, map[string]interface{}{
					"kind":      "xnkAsgn",
					"asgnLeft":  convertToXLang(kv.Key, stats),
					"asgnRight": convertExprWithType(kv.Value, u.Elt, stats),
				})
				continue
			}
			elems = append(elems, convertExprWithType(e, u.Elt, stats))
		}
		kind := "xnkSequenceLiteral"
		if u.Len != nil {
			kind = "xnkArrayLiteral"
		}
		stats.Constructs[kind]++
		return map[string]interface{}{
			"kind":           kind,
			"elements":       elems,
			"collectionType": convertType(typ, stats),
		}
	case *ast.MapType:
		stats.Constructs["xnkMapLiteral"]++
		entries := []interface{}{}
		for _, elt := range n.Elts {
			if kv, ok := elt.(*ast.KeyValueExpr); ok {
				entries = append(entries, map[string]interface{}{
					"kind":  "xnkDictEntry",
					"key":   convertExprWithType(kv.Key, u.Key, stats),
					"value": convertExprWithType(kv.Value, u.Value, stats),
				})
			}
		}
		return map[string]interface{}{
			"kind":           "xnkMapLiteral",
			"entries":        entries,
			"mapLiteralType": convertType(typ, stats),
		}
	}
	// a construction: named fields, or every field in order
	stats.Constructs["xnkCallExpr(construct)"]++
	var fieldTypes map[string]ast.Expr
	if st, ok := underlying(typ).(*ast.StructType); ok && st.Fields != nil {
		fieldTypes = map[string]ast.Expr{}
		for _, f := range st.Fields.List {
			for _, nm := range f.Names {
				fieldTypes[nm.Name] = f.Type
			}
		}
	}
	args := []interface{}{}
	for _, elt := range n.Elts {
		if kv, ok := elt.(*ast.KeyValueExpr); ok {
			name := exprName(kv.Key)
			args = append(args, map[string]interface{}{
				"kind":     "xnkArgument",
				"argName":  name,
				"argValue": convertExprWithType(kv.Value, fieldTypes[name], stats),
			})
		} else {
			args = append(args, map[string]interface{}{
				"kind":     "xnkArgument",
				"argName":  nil,
				"argValue": convertToXLang(elt, stats),
			})
		}
	}
	var callee interface{}
	switch t := typ.(type) {
	case *ast.Ident:
		callee = map[string]interface{}{"kind": "xnkIdentifier", "identName": t.Name}
	default:
		callee = map[string]interface{}{"kind": "xnkIdentifier", "identName": fmt.Sprintf("%v", t)}
	}
	return map[string]interface{}{
		"kind":          "xnkCallExpr",
		"callee":        callee,
		"args":          args,
		"isConstructor": true,
	}
}

// compoundAssignOps maps Go's assigning operators to XLang's BinaryOp
// spellings (xlangtypes.nim). `&^=` has no XLang operator.
var compoundAssignOps = map[token.Token]string{
	token.ADD_ASSIGN: "adda", token.SUB_ASSIGN: "suba", token.MUL_ASSIGN: "mula",
	token.QUO_ASSIGN: "diva", token.REM_ASSIGN: "moda", token.AND_ASSIGN: "bitanda",
	token.OR_ASSIGN: "bitora", token.XOR_ASSIGN: "bitxora", token.SHL_ASSIGN: "shla",
	token.SHR_ASSIGN: "shra",
}

func convertCaseClause(clause *ast.CaseClause, stats *Statistics) map[string]interface{} {
	values := []interface{}{}
	for _, expr := range clause.List {
		values = append(values, convertToXLang(expr, stats))
	}

	// A trailing `fallthrough` is the clause's flag, not a statement: Go
	// allows it only as the last statement of a case.
	stmts := clause.Body
	fallsThrough := false
	if n := len(stmts); n > 0 {
		if br, ok := stmts[n-1].(*ast.BranchStmt); ok && br.Tok == token.FALLTHROUGH {
			fallsThrough = true
			stmts = stmts[:n-1]
		}
	}

	body := []interface{}{}
	for _, stmt := range stmts {
		body = append(body, convertToXLang(stmt, stats))
	}

	// If no values, it's the default case
	if len(values) == 0 {
		return map[string]interface{}{
			"kind": "xnkDefaultClause",
			"defaultBody": map[string]interface{}{
				"kind":      "xnkBlockStmt",
				"blockBody": body,
			},
		}
	}

	return map[string]interface{}{
		"kind":       "xnkCaseClause",
		"caseValues": values,
		"caseBody": map[string]interface{}{
			"kind":      "xnkBlockStmt",
			"blockBody": body,
		},
		"caseFallthrough": fallsThrough,
	}
}

func convertCommClause(clause *ast.CommClause, stats *Statistics) map[string]interface{} {
	// Communication clause in select statement
	stats.Constructs["xnkExternal_GoCommClause"]++

	body := []interface{}{}
	for _, stmt := range clause.Body {
		converted := convertToXLang(stmt, stats)
		if converted != nil {
			body = append(body, converted)
		}
	}

	// Default case in select
	if clause.Comm == nil {
		return map[string]interface{}{
			"kind":      "xnkExternal_GoCommClause",
			"extCommOp": nil,
			"extCommBody": map[string]interface{}{
				"kind":      "xnkBlockStmt",
				"blockBody": body,
			},
			"extCommIsDefault": true,
		}
	}

	return map[string]interface{}{
		"kind":      "xnkExternal_GoCommClause",
		"extCommOp": convertToXLang(clause.Comm, stats),
		"extCommBody": map[string]interface{}{
			"kind":      "xnkBlockStmt",
			"blockBody": body,
		},
		"extCommIsDefault": false,
	}
}

func convertTypeSwitchCase(clause *ast.CaseClause, stats *Statistics) map[string]interface{} {
	// Type case in type switch
	stats.Constructs["xnkExternal_GoTypeCase"]++
	types := []interface{}{}
	for _, expr := range clause.List {
		types = append(types, convertType(expr, stats))
	}

	body := []interface{}{}
	for _, stmt := range clause.Body {
		converted := convertToXLang(stmt, stats)
		if converted != nil {
			body = append(body, converted)
		}
	}

	// Default case
	if len(types) == 0 {
		return map[string]interface{}{
			"kind":             "xnkExternal_GoTypeCase",
			"extTypeCaseTypes": []interface{}{},
			"extTypeCaseBody": map[string]interface{}{
				"kind":      "xnkBlockStmt",
				"blockBody": body,
			},
			"extTypeCaseIsDefault": true,
		}
	}

	return map[string]interface{}{
		"kind":             "xnkExternal_GoTypeCase",
		"extTypeCaseTypes": types,
		"extTypeCaseBody": map[string]interface{}{
			"kind":      "xnkBlockStmt",
			"blockBody": body,
		},
		"extTypeCaseIsDefault": false,
	}
}

func printStatistics(stats *Statistics) {
	fmt.Println("\nXLang Node Statistics:")
	fmt.Println("======================")
	for construct, count := range stats.Constructs {
		fmt.Printf("%-25s: %d\n", construct, count)
	}
	fmt.Printf("\nTotal XLang node types: %d\n", len(stats.Constructs))

	// Print unhandled types breakdown
	if len(stats.UnhandledTypes) > 0 {
		fmt.Println("\nUnhandled AST Node Types:")
		fmt.Println("=========================")
		for typeName, count := range stats.UnhandledTypes {
			fmt.Printf("%-40s: %d\n", typeName, count)
		}
		fmt.Println("\nSample locations:")
		for _, sample := range stats.UnhandledSamples {
			fmt.Printf("  %s\n", sample)
		}
	}
}
