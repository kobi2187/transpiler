import com.github.javaparser.JavaParser;
import com.github.javaparser.ParseResult;
import com.github.javaparser.ast.*;
import com.github.javaparser.ast.body.*;
import com.github.javaparser.ast.expr.*;
import com.github.javaparser.ast.stmt.*;
import com.github.javaparser.ast.type.*;
import com.github.javaparser.ast.modules.*;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.fasterxml.jackson.databind.node.ArrayNode;

import java.io.FileInputStream;
import java.io.FileWriter;
import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;
import java.util.ArrayList;
import java.util.List;

/**
 * Comprehensive Java to XLang Parser
 * Converts Java source code to XLang intermediate representation JSON.
 * Supports all Java language features through Java 24.
 */
public class JavaToXLangParser {
    private static final ObjectMapper mapper = new ObjectMapper();
    private static final Map<String, Integer> statistics = new HashMap<>();

    // Binary operator mapping: Java syntax -> XLang semantic operator
    private static final Map<String, String> BINARY_OP_MAP = new HashMap<>();
    static {
        // Arithmetic
        BINARY_OP_MAP.put("+", "add");
        BINARY_OP_MAP.put("-", "sub");
        BINARY_OP_MAP.put("*", "mul");
        BINARY_OP_MAP.put("/", "div");
        BINARY_OP_MAP.put("%", "mod");
        // Bitwise
        BINARY_OP_MAP.put("&", "bitand");
        BINARY_OP_MAP.put("|", "bitor");
        BINARY_OP_MAP.put("^", "bitxor");
        BINARY_OP_MAP.put("<<", "shl");
        BINARY_OP_MAP.put(">>", "shr");
        BINARY_OP_MAP.put(">>>", "shru");
        // Comparison
        BINARY_OP_MAP.put("==", "eq");
        BINARY_OP_MAP.put("!=", "neq");
        BINARY_OP_MAP.put("<", "lt");
        BINARY_OP_MAP.put("<=", "le");
        BINARY_OP_MAP.put(">", "gt");
        BINARY_OP_MAP.put(">=", "ge");
        // Logical
        BINARY_OP_MAP.put("&&", "and");
        BINARY_OP_MAP.put("||", "or");
        // Compound assignment
        BINARY_OP_MAP.put("+=", "adda");
        BINARY_OP_MAP.put("-=", "suba");
        BINARY_OP_MAP.put("*=", "mula");
        BINARY_OP_MAP.put("/=", "diva");
        BINARY_OP_MAP.put("%=", "moda");
        BINARY_OP_MAP.put("&=", "bitanda");
        BINARY_OP_MAP.put("|=", "bitora");
        BINARY_OP_MAP.put("^=", "bitxora");
        BINARY_OP_MAP.put("<<=", "shla");
        BINARY_OP_MAP.put(">>=", "shra");
        BINARY_OP_MAP.put(">>>=", "shrua");
    }

    // Unary operator mapping: Java syntax -> XLang semantic operator
    private static final Map<String, String> UNARY_OP_MAP = new HashMap<>();
    static {
        UNARY_OP_MAP.put("-", "neg");
        UNARY_OP_MAP.put("+", "pos");
        UNARY_OP_MAP.put("!", "not");
        UNARY_OP_MAP.put("~", "bitnot");
        // Increment/decrement handled separately based on prefix/postfix
    }

    private static String mapBinaryOp(String javaOp) {
        return BINARY_OP_MAP.getOrDefault(javaOp, javaOp);
    }

    private static String mapUnaryOp(String javaOp, boolean isPrefix) {
        if (javaOp.equals("++")) {
            return isPrefix ? "preinc" : "postinc";
        } else if (javaOp.equals("--")) {
            return isPrefix ? "predec" : "postdec";
        }
        return UNARY_OP_MAP.getOrDefault(javaOp, javaOp);
    }

    public static void main(String[] args) throws Exception {
        if (args.length < 1 || args.length > 2) {
            System.err.println("Usage: java JavaToXLangParser FILE.java | DIR [OUTDIR]");
            System.exit(2);
        }
        File input = new File(args[0]);
        if (!input.exists()) {
            System.err.println(args[0] + ": no such file or directory");
            System.exit(2);
        }
        if (input.isDirectory()) {
            System.exit(processDirectory(input.toPath(), Path.of(args.length > 1 ? args[1] : args[0])));
        }
        try {
            // UTF-8 whatever the platform's charset: a source's non-ASCII text
            // must reach the JSON as written
            System.setOut(new java.io.PrintStream(new java.io.FileOutputStream(java.io.FileDescriptor.out), true, "UTF-8"));
            System.out.println(convertFile(input));
            printStatistics();
        } catch (Throwable e) {
            System.err.println(args[0] + ": " + reason(e));
            System.exit(1);
        }
    }

    /** A hidden, dependency or build output directory: not entered (src/parsers/README.md). */
    private static boolean skippedDir(String name) {
        return (name.startsWith(".") && !name.equals(".") && !name.equals(".."))
            || List.of("node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__").contains(name);
    }

    private static String reason(Throwable e) {
        String m = e.getMessage();
        return (m == null || m.isEmpty() ? e.getClass().getSimpleName() : m).replace('\n', ' ');
    }

    /** Every .java file under dir, each to out/REL.xljs. A file that fails is
     *  logged and counted; the run goes on. Returns the exit status. */
    private static int processDirectory(Path dir, Path out) throws IOException {
        List<Path> files = new ArrayList<>();
        Files.walkFileTree(dir, new java.nio.file.SimpleFileVisitor<Path>() {
            @Override
            public java.nio.file.FileVisitResult preVisitDirectory(Path d, java.nio.file.attribute.BasicFileAttributes a) {
                return !d.equals(dir) && skippedDir(d.getFileName().toString())
                    ? java.nio.file.FileVisitResult.SKIP_SUBTREE : java.nio.file.FileVisitResult.CONTINUE;
            }
            @Override
            public java.nio.file.FileVisitResult visitFile(Path f, java.nio.file.attribute.BasicFileAttributes a) {
                if (f.toString().endsWith(".java")) files.add(f);
                return java.nio.file.FileVisitResult.CONTINUE;
            }
        });
        files.sort(null);
        List<String> failures = new ArrayList<>();
        for (Path f : files) {
            String rel = dir.relativize(f).toString();
            try {
                String json = convertFile(f.toFile());
                Path dest = out.resolve(rel.replaceAll("\\.java$", ".xljs"));
                Files.createDirectories(dest.getParent());
                Files.writeString(dest, json);
            } catch (Throwable e) {
                String msg = rel + ": " + reason(e);
                System.err.println("FAIL " + msg);
                failures.add(msg);
            }
        }
        System.err.println(files.size() + " files: " + (files.size() - failures.size()) + " converted, "
            + failures.size() + " failed");
        failures.forEach(m -> System.err.println("  " + m));
        return failures.isEmpty() ? 0 : 1;
    }

    /** One file's XLang; a parse problem is thrown as the file's failure. */
    private static String convertFile(File javaFile) throws Exception {
        String filePath = javaFile.getAbsolutePath();
        ParseResult<CompilationUnit> parseResult;
        try (FileInputStream in = new FileInputStream(filePath)) {
            parseResult = new JavaParser().parse(in);
        }
        if (!parseResult.isSuccessful() || parseResult.getResult().isEmpty()) {
            String problem = parseResult.getProblems().isEmpty() ? "parse failed"
                : parseResult.getProblems().get(0).getVerboseMessage();
            throw new Exception("parse error: " + problem);
        }
        ObjectNode xlangAst = convertToXLang(parseResult.getResult().get(), filePath);
        return mapper.writerWithDefaultPrettyPrinter().writeValueAsString(xlangAst);
    }

    private static void printStatistics() {
        if (!statistics.isEmpty()) {
            System.err.println("\nJava AST Node Statistics:");
            System.err.println("=========================");
            statistics.entrySet().stream()
                .sorted(Map.Entry.<String, Integer>comparingByKey())
                .forEach(e -> System.err.printf("%-25s: %d%n", e.getKey(), e.getValue()));
            System.err.println("-------------------------");
            System.err.println("Total node types: " + statistics.size());
        }
    }

    private static void incrementStat(String key) {
        statistics.put(key, statistics.getOrDefault(key, 0) + 1);
    }

    private static ObjectNode convertToXLang(CompilationUnit cu, String filePath) {
        incrementStat("CompilationUnit");
        ObjectNode root = mapper.createObjectNode();
        root.put("kind", "xnkFile");
        root.put("fileName", new File(filePath).getName());
        root.put("sourceLang", "java");

        ArrayNode declarations = mapper.createArrayNode();

        // Add package declaration to moduleDecls (as first element if present)
        cu.getPackageDeclaration().ifPresent(pkg -> {
            incrementStat("PackageDeclaration");
            declarations.add(convertPackageDeclaration(pkg));
        });

        // Add imports to moduleDecls
        if (cu.getImports().isNonEmpty()) {
            ArrayNode imports = convertImports(cu.getImports());
            imports.forEach(declarations::add);
        }

        // Handle module declaration (Java 9+)
        cu.getModule().ifPresent(module -> {
            incrementStat("ModuleDeclaration");
            declarations.add(convertModuleDeclaration(module));
        });

        // Add type declarations
        cu.getTypes().forEach(type -> declarations.add(convertTypeDeclaration(type)));

        root.set("moduleDecls", declarations);

        return root;
    }

    private static ObjectNode convertPackageDeclaration(PackageDeclaration pkg) {
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkNamespace");
        node.put("namespaceName", pkg.getNameAsString());
        // Java package declarations don't have a body - they're just labels
        // But xlangtypes expects namespaceBody field, so provide empty array
        node.set("namespaceBody", mapper.createArrayNode());
        return node;
    }

    private static ArrayNode convertImports(NodeList<ImportDeclaration> imports) {
        ArrayNode importsArray = mapper.createArrayNode();
        imports.forEach(imp -> {
            incrementStat("ImportDeclaration");
            ObjectNode importNode = mapper.createObjectNode();
            importNode.put("kind", "xnkImport");
            importNode.put("importPath", imp.getNameAsString());
            if (imp.isStatic()) {
                importNode.put("isStatic", true);
            }
            if (imp.isAsterisk()) {
                importNode.put("importKind", "ikNamespace");
            }
            importsArray.add(importNode);
        });
        return importsArray;
    }

    private static ObjectNode convertModuleDeclaration(ModuleDeclaration module) {
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkModule");
        node.put("moduleName", module.getNameAsString());
        node.put("isOpen", module.isOpen());

        ArrayNode directives = mapper.createArrayNode();
        module.getDirectives().forEach(directive ->
            directives.add(convertModuleDirective(directive)));
        node.set("directives", directives);

        return node;
    }

    private static ObjectNode convertModuleDirective(ModuleDirective directive) {
        ObjectNode node = mapper.createObjectNode();
        incrementStat("ModuleDirective");

        if (directive instanceof ModuleRequiresDirective) {
            ModuleRequiresDirective req = (ModuleRequiresDirective) directive;
            node.put("kind", "xnkRequiresDirective");
            node.put("moduleName", req.getNameAsString());
            node.put("isStatic", req.isStatic());
            node.put("isTransitive", req.isTransitive());
        } else if (directive instanceof ModuleExportsDirective) {
            ModuleExportsDirective exp = (ModuleExportsDirective) directive;
            node.put("kind", "xnkExportsDirective");
            node.put("packageName", exp.getNameAsString());
            if (exp.getModuleNames().isNonEmpty()) {
                ArrayNode modules = mapper.createArrayNode();
                exp.getModuleNames().forEach(m -> modules.add(m.asString()));
                node.set("toModules", modules);
            }
        } else if (directive instanceof ModuleOpensDirective) {
            ModuleOpensDirective opens = (ModuleOpensDirective) directive;
            node.put("kind", "xnkOpensDirective");
            node.put("packageName", opens.getNameAsString());
            if (opens.getModuleNames().isNonEmpty()) {
                ArrayNode modules = mapper.createArrayNode();
                opens.getModuleNames().forEach(m -> modules.add(m.asString()));
                node.set("toModules", modules);
            }
        } else if (directive instanceof ModuleUsesDirective) {
            ModuleUsesDirective uses = (ModuleUsesDirective) directive;
            node.put("kind", "xnkUsesDirective");
            node.put("serviceName", uses.getNameAsString());
        } else if (directive instanceof ModuleProvidesDirective) {
            ModuleProvidesDirective provides = (ModuleProvidesDirective) directive;
            node.put("kind", "xnkProvidesDirective");
            node.put("serviceName", provides.getNameAsString());
            ArrayNode implementations = mapper.createArrayNode();
            provides.getWith().forEach(impl -> implementations.add(impl.asString()));
            node.set("implementations", implementations);
        } else {
            node.put("kind", "xnkModuleDirective");
            node.put("directiveType", directive.getClass().getSimpleName());
        }
        return node;
    }

    private static ObjectNode convertTypeDeclaration(TypeDeclaration<?> type) {
        ObjectNode node = mapper.createObjectNode();

        if (type instanceof ClassOrInterfaceDeclaration) {
            ClassOrInterfaceDeclaration coid = (ClassOrInterfaceDeclaration) type;
            incrementStat(coid.isInterface() ? "InterfaceDeclaration" : "ClassDeclaration");
            node.put("kind", coid.isInterface() ? "xnkInterfaceDecl" : "xnkClassDecl");
            node.put("typeNameDecl", coid.getNameAsString());

            // Handle sealed types (Java 17+) - if supported by JavaParser version
            // Note: Not all JavaParser versions support isSealed()
            try {
                java.lang.reflect.Method isSealedMethod = coid.getClass().getMethod("isSealed");
                Boolean isSealed = (Boolean) isSealedMethod.invoke(coid);
                if (isSealed != null && isSealed) {
                    node.put("isSealed", true);
                }
            } catch (Exception e) {
                // Sealed classes not supported in this JavaParser version
            }

            ArrayNode baseTypes = mapper.createArrayNode();
            coid.getExtendedTypes().forEach(t -> baseTypes.add(convertType(t)));
            coid.getImplementedTypes().forEach(t -> baseTypes.add(convertType(t)));
            node.set("baseTypes", baseTypes);

            ArrayNode members = mapper.createArrayNode();
            coid.getMembers().forEach(member -> members.add(convertClassMember(member)));
            node.set("members", members);

            // Inline modifier fields
            node.put("typeIsStatic", coid.isStatic());
            node.put("typeIsFinal", coid.isFinal());
            node.put("typeIsAbstract", coid.isAbstract());
            node.put("typeIsPrivate", coid.isPrivate());
            node.put("typeIsProtected", coid.isProtected());
            node.put("typeIsPublic", coid.isPublic());

        } else if (type instanceof EnumDeclaration) {
            incrementStat("EnumDeclaration");
            EnumDeclaration enumDecl = (EnumDeclaration) type;
            node.put("kind", "xnkEnumDecl");
            node.put("enumName", enumDecl.getNameAsString());

            ArrayNode enumMembers = mapper.createArrayNode();
            enumDecl.getEntries().forEach(entry -> {
                incrementStat("EnumConstantDeclaration");
                ObjectNode memberNode = mapper.createObjectNode();
                memberNode.put("kind", "xnkEnumMember");
                memberNode.put("enumMemberName", entry.getNameAsString());
                if (!entry.getArguments().isEmpty()) {
                    ArrayNode args = mapper.createArrayNode();
                    entry.getArguments().forEach(a -> args.add(convertExpression(a)));
                    memberNode.set("enumMemberArgs", args);
                }
                enumMembers.add(memberNode);
            });
            node.set("enumMembers", enumMembers);
            // methods, fields and constructors of a rich enum
            ArrayNode enumBody = mapper.createArrayNode();
            enumDecl.getMembers().forEach(member -> enumBody.add(convertClassMember(member)));
            node.set("enumBody", enumBody);

            // Inline visibility fields
            node.put("enumIsPrivate", enumDecl.isPrivate());
            node.put("enumIsProtected", enumDecl.isProtected());
            node.put("enumIsPublic", enumDecl.isPublic());

        } else if (type instanceof AnnotationDeclaration) {
            incrementStat("AnnotationDeclaration");
            AnnotationDeclaration annDecl = (AnnotationDeclaration) type;
            node.put("kind", "xnkInterfaceDecl");  // Annotations are special interfaces
            node.put("typeNameDecl", annDecl.getNameAsString());
            node.put("isAnnotation", true);

            ArrayNode members = mapper.createArrayNode();
            annDecl.getMembers().forEach(member -> members.add(convertAnnotationMember(member)));
            node.set("members", members);

        } else if (type instanceof RecordDeclaration) {
            incrementStat("RecordDeclaration");
            RecordDeclaration recordDecl = (RecordDeclaration) type;
            node.put("kind", "xnkClassDecl");
            node.put("typeNameDecl", recordDecl.getNameAsString());
            node.put("isRecord", true);

            ArrayNode parameters = mapper.createArrayNode();
            recordDecl.getParameters().forEach(param ->
                parameters.add(convertParameter(param)));
            node.set("recordComponents", parameters);

            ArrayNode members = mapper.createArrayNode();
            recordDecl.getMembers().forEach(member -> members.add(convertClassMember(member)));
            if (members.size() > 0) {
                node.set("members", members);
            }

            if (recordDecl.getImplementedTypes().isNonEmpty()) {
                ArrayNode interfaces = mapper.createArrayNode();
                recordDecl.getImplementedTypes().forEach(t -> interfaces.add(convertType(t)));
                node.set("implementedTypes", interfaces);
            }
        }

        return node;
    }

    private static ObjectNode convertClassMember(BodyDeclaration<?> member) {
        if (member instanceof MethodDeclaration) {
            return convertMethodDeclaration((MethodDeclaration) member);
        } else if (member instanceof FieldDeclaration) {
            return convertFieldDeclaration((FieldDeclaration) member);
        } else if (member instanceof ConstructorDeclaration) {
            return convertConstructorDeclaration((ConstructorDeclaration) member);
        } else if (member instanceof InitializerDeclaration) {
            return convertInitializerDeclaration((InitializerDeclaration) member);
        } else if (member instanceof ClassOrInterfaceDeclaration) {
            incrementStat("NestedClassDeclaration");
            return convertTypeDeclaration((ClassOrInterfaceDeclaration) member);
        } else if (member instanceof EnumDeclaration) {
            incrementStat("NestedEnumDeclaration");
            return convertTypeDeclaration((EnumDeclaration) member);
        }
        return mapper.createObjectNode().put("kind", "xnkUnknown");
    }

    /**
     * Convert a field declaration, expanding multiple variable declarators into separate field declarations.
     * Returns an array node containing one xnkFieldDecl per variable.
     */
    private static ArrayNode convertFieldDeclarationExpanded(FieldDeclaration field) {
        ArrayNode fields = mapper.createArrayNode();

        field.getVariables().forEach(var -> {
            incrementStat("FieldDeclaration");
            ObjectNode node = mapper.createObjectNode();
            node.put("kind", "xnkFieldDecl");

            node.put("fieldName", var.getNameAsString());
            var.getInitializer().ifPresent(init ->
                node.set("fieldInitializer", convertExpression(init)));

            node.set("fieldType", convertType(var.getType()));
            fields.add(node);
        });

        return fields;
    }

    private static ObjectNode convertMethodDeclaration(MethodDeclaration method) {
        incrementStat("MethodDeclaration");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkMethodDecl");
        node.put("methodName", method.getNameAsString());

        node.set("mparams", convertParameters(method.getParameters()));
        node.set("mreturnType", convertType(method.getType()));
        if (method.getTypeParameters().isNonEmpty()) {
            node.set("methodGenericParams", convertTypeParameters(method.getTypeParameters()));
        }
        // mbody is required by xlangtypes - use empty block for abstract methods
        if (method.getBody().isPresent()) {
            node.set("mbody", convertBlockStmt(method.getBody().get()));
        } else {
            // Abstract method - create empty block
            ObjectNode emptyBlock = mapper.createObjectNode();
            emptyBlock.put("kind", "xnkBlockStmt");
            emptyBlock.set("blockBody", mapper.createArrayNode());
            node.set("mbody", emptyBlock);
        }

        // Inline modifier fields
        node.put("methodIsAsync", false); // Java doesn't have async methods
        node.put("methodIsStatic", method.isStatic());
        node.put("methodIsAbstract", method.isAbstract());
        node.put("methodIsFinal", method.isFinal());
        node.put("methodIsPrivate", method.isPrivate());
        node.put("methodIsProtected", method.isProtected());
        node.put("methodIsPublic", method.isPublic());

        return node;
    }

    private static ObjectNode convertFieldDeclaration(FieldDeclaration field) {
        incrementStat("FieldDeclaration");
        // `int a = 1, b;`: one field each, in a block (the model flattens a
        // block of members)
        if (field.getVariables().size() > 1) {
            ObjectNode block = mapper.createObjectNode();
            block.put("kind", "xnkBlockStmt");
            ArrayNode fields = mapper.createArrayNode();
            for (VariableDeclarator v : field.getVariables()) fields.add(convertFieldDeclarator(field, v));
            block.set("blockBody", fields);
            return block;
        }
        return convertFieldDeclarator(field, field.getVariables().get(0));
    }

    private static ObjectNode convertFieldDeclarator(FieldDeclaration field, VariableDeclarator var) {
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkFieldDecl");
        node.put("fieldName", var.getNameAsString());
        node.set("fieldType", convertType(var.getType()));
        var.getInitializer().ifPresent(init ->
            node.set("fieldInitializer", convertExpression(init)));

        // Inline modifier fields
        node.put("fieldIsStatic", field.isStatic());
        node.put("fieldIsFinal", field.isFinal());
        node.put("fieldIsVolatile", field.isVolatile());
        node.put("fieldIsTransient", field.isTransient());
        node.put("fieldIsPrivate", field.isPrivate());
        node.put("fieldIsProtected", field.isProtected());
        node.put("fieldIsPublic", field.isPublic());

        return node;
    }

    private static ObjectNode convertConstructorDeclaration(ConstructorDeclaration constructor) {
        incrementStat("ConstructorDeclaration");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkConstructorDecl");

        node.set("constructorParams", convertParameters(constructor.getParameters()));
        node.set("constructorInitializers", mapper.createArrayNode()); // Java doesn't have C#-style field initializers
        node.set("constructorBody", convertBlockStmt(constructor.getBody()));

        // Inline visibility fields
        node.put("constructorIsPrivate", constructor.isPrivate());
        node.put("constructorIsProtected", constructor.isProtected());
        node.put("constructorIsPublic", constructor.isPublic());

        return node;
    }

    private static ObjectNode convertInitializerDeclaration(InitializerDeclaration initializer) {
        incrementStat("InitializerDeclaration");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkInitializerBlock");
        node.put("initIsStatic", initializer.isStatic());
        ObjectNode body = mapper.createObjectNode();
        body.put("kind", "xnkBlockStmt");
        ArrayNode statements = mapper.createArrayNode();
        initializer.getBody().getStatements().forEach(stmt -> statements.add(convertStatement(stmt)));
        body.set("blockBody", statements);
        node.set("initBody", body);
        return node;
    }

    private static ObjectNode convertAnnotationMember(BodyDeclaration<?> member) {
        if (member instanceof AnnotationMemberDeclaration) {
            incrementStat("AnnotationMemberDeclaration");
            AnnotationMemberDeclaration amd = (AnnotationMemberDeclaration) member;
            ObjectNode node = mapper.createObjectNode();
            node.put("kind", "xnkMethodDecl");
            node.put("methodName", amd.getNameAsString());
            node.set("mreturnType", convertType(amd.getType()));
            // Annotation members don't have params or body, but xlangtypes requires mbody
            node.set("mparams", mapper.createArrayNode());
            ObjectNode emptyBlock = mapper.createObjectNode();
            emptyBlock.put("kind", "xnkBlockStmt");
            emptyBlock.set("blockBody", mapper.createArrayNode());
            node.set("mbody", emptyBlock);
            node.put("methodIsAsync", false);
            return node;
        }
        return mapper.createObjectNode().put("kind", "xnkUnknown");
    }

    private static ArrayNode convertParameters(NodeList<Parameter> parameters) {
        ArrayNode params = mapper.createArrayNode();
        parameters.forEach(param -> params.add(convertParameter(param)));
        return params;
    }

    private static ObjectNode convertParameter(Parameter param) {
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkParameter");
        node.put("paramName", param.getNameAsString());
        node.set("paramType", convertType(param.getType()));
        if (param.isVarArgs()) {
            node.put("isVariadic", true);
        }
        if (param.getAnnotations().isNonEmpty()) {
            node.set("decorators", convertAnnotations(param.getAnnotations()));
        }
        return node;
    }

    private static ObjectNode convertBlockStmt(BlockStmt body) {
        incrementStat("BlockStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkBlockStmt");
        ArrayNode statements = mapper.createArrayNode();
        body.getStatements().forEach(stmt -> statements.add(convertStatement(stmt)));
        node.set("blockBody", statements);
        return node;
    }

    // STATEMENT CONVERTERS (22 types)

    private static ObjectNode convertStatement(Statement stmt) {
        if (stmt instanceof ExpressionStmt) {
            incrementStat("ExpressionStmt");
            return convertExpression(((ExpressionStmt) stmt).getExpression());
        } else if (stmt instanceof BlockStmt) {
            return convertBlockStmt((BlockStmt) stmt);
        } else if (stmt instanceof IfStmt) {
            return convertIfStatement((IfStmt) stmt);
        } else if (stmt instanceof WhileStmt) {
            return convertWhileStatement((WhileStmt) stmt);
        } else if (stmt instanceof ForStmt) {
            return convertForStatement((ForStmt) stmt);
        } else if (stmt instanceof ForEachStmt) {
            return convertForEachStatement((ForEachStmt) stmt);
        } else if (stmt instanceof DoStmt) {
            return convertDoWhileStatement((DoStmt) stmt);
        } else if (stmt instanceof SwitchStmt) {
            return convertSwitchStatement((SwitchStmt) stmt);
        } else if (stmt instanceof ReturnStmt) {
            return convertReturnStatement((ReturnStmt) stmt);
        } else if (stmt instanceof ThrowStmt) {
            return convertThrowStatement((ThrowStmt) stmt);
        } else if (stmt instanceof TryStmt) {
            return convertTryStatement((TryStmt) stmt);
        } else if (stmt instanceof BreakStmt) {
            return convertBreakStatement((BreakStmt) stmt);
        } else if (stmt instanceof ContinueStmt) {
            return convertContinueStatement((ContinueStmt) stmt);
        } else if (stmt instanceof LabeledStmt) {
            return convertLabeledStatement((LabeledStmt) stmt);
        } else if (stmt instanceof AssertStmt) {
            return convertAssertStatement((AssertStmt) stmt);
        } else if (stmt instanceof SynchronizedStmt) {
            return convertSynchronizedStatement((SynchronizedStmt) stmt);
        } else if (stmt instanceof YieldStmt) {
            return convertYieldStatement((YieldStmt) stmt);
        } else if (stmt instanceof EmptyStmt) {
            incrementStat("EmptyStmt");
            return mapper.createObjectNode().put("kind", "xnkEmptyStmt");
        } else if (stmt instanceof ExplicitConstructorInvocationStmt) {
            return convertExplicitConstructorInvocationStmt((ExplicitConstructorInvocationStmt) stmt);
        } else if (stmt instanceof LocalClassDeclarationStmt) {
            return convertLocalClassDeclarationStmt((LocalClassDeclarationStmt) stmt);
        } else if (stmt instanceof LocalRecordDeclarationStmt) {
            return convertLocalRecordDeclarationStmt((LocalRecordDeclarationStmt) stmt);
        } else if (stmt instanceof UnparsableStmt) {
            incrementStat("UnparsableStmt");
            return mapper.createObjectNode().put("kind", "xnkUnknown");
        }
        incrementStat("UnknownStatement");
        return mapper.createObjectNode().put("kind", "xnkUnknown");
    }

    private static ObjectNode convertIfStatement(IfStmt stmt) {
        incrementStat("IfStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkIfStmt");
        node.set("ifCondition", convertExpression(stmt.getCondition()));
        node.set("ifBody", convertStatement(stmt.getThenStmt()));
        // elifBranches is required - always include (empty array for simple if-else)
        node.set("elifBranches", mapper.createArrayNode());
        stmt.getElseStmt().ifPresent(elseStmt ->
            node.set("elseBody", convertStatement(elseStmt)));
        return node;
    }

    private static ObjectNode convertWhileStatement(WhileStmt stmt) {
        incrementStat("WhileStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkWhileStmt");
        node.set("whileCondition", convertExpression(stmt.getCondition()));
        node.set("whileBody", convertStatement(stmt.getBody()));
        return node;
    }

    private static ObjectNode convertForStatement(ForStmt stmt) {
        incrementStat("ForStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkExternal_ForStmt");
        // Convert init - may be multiple expressions or a single var decl
        if (stmt.getInitialization().isNonEmpty()) {
            if (stmt.getInitialization().size() == 1) {
                node.set("extForInit", convertExpression(stmt.getInitialization().get(0)));
            } else {
                ArrayNode initialization = mapper.createArrayNode();
                stmt.getInitialization().forEach(init -> initialization.add(convertExpression(init)));
                node.set("extForInit", initialization);
            }
        }
        stmt.getCompare().ifPresent(compare ->
            node.set("extForCond", convertExpression(compare)));
        if (stmt.getUpdate().isNonEmpty()) {
            if (stmt.getUpdate().size() == 1) {
                node.set("extForIncrement", convertExpression(stmt.getUpdate().get(0)));
            } else {
                ArrayNode update = mapper.createArrayNode();
                stmt.getUpdate().forEach(upd -> update.add(convertExpression(upd)));
                node.set("extForIncrement", update);
            }
        }
        node.set("extForBody", convertStatement(stmt.getBody()));
        return node;
    }

    private static ObjectNode convertForEachStatement(ForEachStmt stmt) {
        incrementStat("ForEachStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkForeachStmt");
        node.set("foreachVar", convertVariableDeclarationExpr(stmt.getVariable()));
        node.set("foreachIter", convertExpression(stmt.getIterable()));
        node.set("foreachBody", convertStatement(stmt.getBody()));
        return node;
    }

    private static ObjectNode convertDoWhileStatement(DoStmt stmt) {
        incrementStat("DoStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkExternal_DoWhile");
        node.set("extDoWhileBody", convertStatement(stmt.getBody()));
        node.set("extDoWhileCondition", convertExpression(stmt.getCondition()));
        return node;
    }

    private static ObjectNode convertSwitchStatement(SwitchStmt stmt) {
        incrementStat("SwitchStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkSwitchStmt");
        node.set("switchExpr", convertExpression(stmt.getSelector()));
        ArrayNode entries = mapper.createArrayNode();
        stmt.getEntries().forEach(entry -> {
            ObjectNode entryNode = mapper.createObjectNode();
            if (entry.getLabels().isNonEmpty()) {
                entryNode.put("kind", "xnkCaseClause");
                ArrayNode labels = mapper.createArrayNode();
                entry.getLabels().forEach(label -> labels.add(convertExpression(label)));
                entryNode.set("caseValues", labels);
                // Build case body as block
                ObjectNode bodyNode = mapper.createObjectNode();
                bodyNode.put("kind", "xnkBlockStmt");
                ArrayNode statements = mapper.createArrayNode();
                entry.getStatements().forEach(s -> statements.add(convertStatement(s)));
                bodyNode.set("blockBody", statements);
                entryNode.set("caseBody", bodyNode);
                // a statement-group case falls into the next one when its
                // statements can complete normally (JLS 14.22); `case X ->` never does
                entryNode.put("caseFallthrough",
                    entry.getType() == SwitchEntry.Type.STATEMENT_GROUP &&
                    canCompleteNormally(entry.getStatements()));
            } else {
                entryNode.put("kind", "xnkDefaultClause");
                ObjectNode bodyNode = mapper.createObjectNode();
                bodyNode.put("kind", "xnkBlockStmt");
                ArrayNode statements = mapper.createArrayNode();
                entry.getStatements().forEach(s -> statements.add(convertStatement(s)));
                bodyNode.set("blockBody", statements);
                entryNode.set("defaultBody", bodyNode);
            }
            entries.add(entryNode);
        });
        node.set("switchCases", entries);
        return node;
    }

    /** Whether control can run off the end of these statements (a simplified JLS 14.22). */
    private static boolean canCompleteNormally(NodeList<Statement> statements) {
        if (statements.isEmpty()) return true;
        return canCompleteNormally(statements.get(statements.size() - 1));
    }

    private static boolean canCompleteNormally(Statement stmt) {
        if (stmt instanceof BreakStmt || stmt instanceof ReturnStmt ||
            stmt instanceof ThrowStmt || stmt instanceof ContinueStmt) return false;
        if (stmt instanceof BlockStmt) return canCompleteNormally(((BlockStmt) stmt).getStatements());
        if (stmt instanceof IfStmt) {
            IfStmt i = (IfStmt) stmt;
            return !i.getElseStmt().isPresent() || canCompleteNormally(i.getThenStmt()) ||
                   canCompleteNormally(i.getElseStmt().get());
        }
        return true;
    }

    private static boolean hasBreakStatement(NodeList<Statement> statements) {
        for (Statement stmt : statements) {
            if (stmt instanceof BreakStmt) return true;
            if (stmt instanceof BlockStmt) {
                if (hasBreakStatement(((BlockStmt) stmt).getStatements())) return true;
            }
        }
        return false;
    }

    private static ObjectNode convertReturnStatement(ReturnStmt stmt) {
        incrementStat("ReturnStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkReturnStmt");
        stmt.getExpression().ifPresent(expr ->
            node.set("returnExpr", convertExpression(expr)));
        return node;
    }

    private static ObjectNode convertThrowStatement(ThrowStmt stmt) {
        incrementStat("ThrowStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkThrowStmt");
        node.set("throwExpr", convertExpression(stmt.getExpression()));
        return node;
    }

    private static ObjectNode convertTryStatement(TryStmt stmt) {
        incrementStat("TryStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkTryStmt");
        node.set("tryBody", convertBlockStmt(stmt.getTryBlock()));

        ArrayNode catchClauses = mapper.createArrayNode();
        stmt.getCatchClauses().forEach(catchClause -> {
            ObjectNode catchNode = mapper.createObjectNode();
            catchNode.put("kind", "xnkCatchStmt");
            catchNode.set("catchType", convertType(catchClause.getParameter().getType()));
            catchNode.put("catchVar", catchClause.getParameter().getNameAsString());
            catchNode.set("catchBody", convertBlockStmt(catchClause.getBody()));
            catchClauses.add(catchNode);
        });
        node.set("catchClauses", catchClauses);

        stmt.getFinallyBlock().ifPresent(finallyBlock ->
            node.set("finallyBody", convertBlockStmt(finallyBlock)));

        // Try-with-resources (Java 7+)
        if (stmt.getResources().isNonEmpty()) {
            ArrayNode resources = mapper.createArrayNode();
            stmt.getResources().forEach(resource -> {
                ObjectNode resourceNode = mapper.createObjectNode();
                resourceNode.put("kind", "xnkResourceItem");
                resourceNode.set("resourceExpr", convertExpression(resource));
                resources.add(resourceNode);
            });
            node.set("tryResources", resources);
        }

        return node;
    }

    private static ObjectNode convertBreakStatement(BreakStmt stmt) {
        incrementStat("BreakStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkBreakStmt");
        stmt.getLabel().ifPresent(label -> node.put("label", label.asString()));
        return node;
    }

    private static ObjectNode convertContinueStatement(ContinueStmt stmt) {
        incrementStat("ContinueStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkContinueStmt");
        stmt.getLabel().ifPresent(label -> node.put("label", label.asString()));
        return node;
    }

    private static ObjectNode convertLabeledStatement(LabeledStmt stmt) {
        incrementStat("LabeledStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkLabeledStmt");
        node.put("labelName", stmt.getLabel().asString());
        node.set("labeledStmt", convertStatement(stmt.getStatement()));
        return node;
    }

    private static ObjectNode convertAssertStatement(AssertStmt stmt) {
        incrementStat("AssertStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkAssertStmt");
        node.set("assertCond", convertExpression(stmt.getCheck()));
        stmt.getMessage().ifPresent(msg ->
            node.set("assertMsg", convertExpression(msg)));
        return node;
    }

    private static ObjectNode convertSynchronizedStatement(SynchronizedStmt stmt) {
        incrementStat("SynchronizedStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkExternal_Lock");
        node.set("extLockExpr", convertExpression(stmt.getExpression()));
        node.set("extLockBody", convertBlockStmt(stmt.getBody()));
        return node;
    }

    private static ObjectNode convertYieldStatement(YieldStmt stmt) {
        incrementStat("YieldStmt");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkIteratorYield");
        node.set("iteratorYieldValue", convertExpression(stmt.getExpression()));
        return node;
    }

    private static ObjectNode convertExplicitConstructorInvocationStmt(ExplicitConstructorInvocationStmt stmt) {
        incrementStat("ExplicitConstructorInvocationStmt");
        ObjectNode node = mapper.createObjectNode();
        // Use xnkThisCall or xnkBaseCall for constructor chains
        node.put("kind", stmt.isThis() ? "xnkThisCall" : "xnkBaseCall");
        ArrayNode arguments = mapper.createArrayNode();
        stmt.getArguments().forEach(arg -> arguments.add(convertExpression(arg)));
        node.set("arguments", arguments);
        return node;
    }

    private static ObjectNode convertLocalClassDeclarationStmt(LocalClassDeclarationStmt stmt) {
        incrementStat("LocalClassDeclarationStmt");
        return convertTypeDeclaration(stmt.getClassDeclaration());
    }

    private static ObjectNode convertLocalRecordDeclarationStmt(LocalRecordDeclarationStmt stmt) {
        incrementStat("LocalRecordDeclarationStmt");
        return convertTypeDeclaration(stmt.getRecordDeclaration());
    }

    // EXPRESSION CONVERTERS (37+ types)

    private static ObjectNode convertExpression(Expression expr) {
        if (expr instanceof BinaryExpr) {
            return convertBinaryExpression((BinaryExpr) expr);
        } else if (expr instanceof UnaryExpr) {
            return convertUnaryExpression((UnaryExpr) expr);
        } else if (expr instanceof MethodCallExpr) {
            return convertMethodCallExpression((MethodCallExpr) expr);
        } else if (expr instanceof FieldAccessExpr) {
            return convertFieldAccessExpression((FieldAccessExpr) expr);
        } else if (expr instanceof ObjectCreationExpr) {
            return convertObjectCreationExpression((ObjectCreationExpr) expr);
        } else if (expr instanceof LambdaExpr) {
            return convertLambdaExpression((LambdaExpr) expr);
        } else if (expr instanceof NameExpr) {
            return convertNameExpression((NameExpr) expr);
        } else if (expr instanceof LiteralExpr) {
            return convertLiteralExpression((LiteralExpr) expr);
        } else if (expr instanceof CastExpr) {
            return convertCastExpression((CastExpr) expr);
        } else if (expr instanceof InstanceOfExpr) {
            return convertInstanceOfExpression((InstanceOfExpr) expr);
        } else if (expr instanceof ConditionalExpr) {
            return convertConditionalExpression((ConditionalExpr) expr);
        } else if (expr instanceof AssignExpr) {
            return convertAssignExpression((AssignExpr) expr);
        } else if (expr instanceof ArrayCreationExpr) {
            return convertArrayCreationExpression((ArrayCreationExpr) expr);
        } else if (expr instanceof ArrayAccessExpr) {
            return convertArrayAccessExpression((ArrayAccessExpr) expr);
        } else if (expr instanceof ArrayInitializerExpr) {
            ObjectNode node = mapper.createObjectNode();
            node.put("kind", "xnkArrayLiteral");
            node.set("elements", convertArrayInitializerExpression((ArrayInitializerExpr) expr));
            return node;
        } else if (expr instanceof EnclosedExpr) {
            return convertEnclosedExpression((EnclosedExpr) expr);
        } else if (expr instanceof MethodReferenceExpr) {
            return convertMethodReferenceExpression((MethodReferenceExpr) expr);
        } else if (expr instanceof ThisExpr) {
            return convertThisExpression((ThisExpr) expr);
        } else if (expr instanceof SuperExpr) {
            return convertSuperExpression((SuperExpr) expr);
        } else if (expr instanceof TypeExpr) {
            return convertTypeExpression((TypeExpr) expr);
        } else if (expr instanceof VariableDeclarationExpr) {
            return convertVariableDeclarationExpr((VariableDeclarationExpr) expr);
        } else if (expr instanceof SwitchExpr) {
            return convertSwitchExpression((SwitchExpr) expr);
        } else if (expr instanceof ClassExpr) {
            return convertClassExpression((ClassExpr) expr);
        } else if (expr instanceof AnnotationExpr) {
            incrementStat("AnnotationExpr");
            ObjectNode node = mapper.createObjectNode();
            node.put("kind", "xnkDecorator");
            node.put("decoratorName", ((AnnotationExpr) expr).getNameAsString());
            return node;
        }
        incrementStat("UnknownExpression");
        return mapper.createObjectNode().put("kind", "xnkUnknown");
    }

    private static ObjectNode convertBinaryExpression(BinaryExpr expr) {
        incrementStat("BinaryExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkBinaryExpr");
        node.set("binaryLeft", convertExpression(expr.getLeft()));
        node.put("binaryOp", mapBinaryOp(expr.getOperator().asString()));
        node.set("binaryRight", convertExpression(expr.getRight()));
        return node;
    }

    private static ObjectNode convertUnaryExpression(UnaryExpr expr) {
        incrementStat("UnaryExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkUnaryExpr");
        boolean isPrefix = expr.getOperator().isPrefix();
        node.put("unaryOp", mapUnaryOp(expr.getOperator().asString(), isPrefix));
        node.set("unaryOperand", convertExpression(expr.getExpression()));
        return node;
    }

    private static ObjectNode convertMethodCallExpression(MethodCallExpr expr) {
        incrementStat("MethodCallExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkCallExpr");

        // Build callee: either just method name, or receiver.methodName
        if (expr.getScope().isPresent()) {
            ObjectNode calleeNode = mapper.createObjectNode();
            calleeNode.put("kind", "xnkMemberAccessExpr");
            calleeNode.set("memberExpr", convertExpression(expr.getScope().get()));
            calleeNode.put("memberName", expr.getNameAsString());
            node.set("callee", calleeNode);
        } else {
            ObjectNode calleeNode = mapper.createObjectNode();
            calleeNode.put("kind", "xnkIdentifier");
            calleeNode.put("identName", expr.getNameAsString());
            node.set("callee", calleeNode);
        }

        ArrayNode arguments = mapper.createArrayNode();
        expr.getArguments().forEach(arg -> arguments.add(convertExpression(arg)));
        node.set("args", arguments);

        // Explicit type arguments (`Collections.<String>emptySet()`) have no
        // place in the schema: the expected type supplies them.
        return node;
    }

    private static ObjectNode convertFieldAccessExpression(FieldAccessExpr expr) {
        incrementStat("FieldAccessExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkMemberAccessExpr");
        node.set("memberExpr", convertExpression(expr.getScope()));
        node.put("memberName", expr.getNameAsString());
        return node;
    }

    private static ObjectNode convertObjectCreationExpression(ObjectCreationExpr expr) {
        incrementStat("ObjectCreationExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkCallExpr");
        node.put("isConstructor", true);
        // Callee is the type being constructed
        node.set("callee", convertType(expr.getType()));
        ArrayNode arguments = mapper.createArrayNode();
        expr.getArguments().forEach(arg -> arguments.add(convertExpression(arg)));
        node.set("args", arguments);

        // Anonymous class body
        expr.getAnonymousClassBody().ifPresent(body -> {
            ArrayNode anonymousBody = mapper.createArrayNode();
            body.forEach(member -> anonymousBody.add(convertClassMember(member)));
            node.set("anonymousClassBody", anonymousBody);
        });

        return node;
    }

    private static ObjectNode convertLambdaExpression(LambdaExpr expr) {
        incrementStat("LambdaExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkLambdaExpr");
        ArrayNode parameters = mapper.createArrayNode();
        expr.getParameters().forEach(param -> {
            ObjectNode paramNode = mapper.createObjectNode();
            paramNode.put("paramName", param.getNameAsString());
            if (param.getType() != null) {
                paramNode.set("paramType", convertType(param.getType()));
            }
            parameters.add(paramNode);
        });
        node.set("lambdaParams", parameters);

        if (expr.getBody().isBlockStmt()) {
            node.set("lambdaBody", convertBlockStmt(expr.getBody().asBlockStmt()));
        } else if (expr.getBody().isExpressionStmt()) {
            node.set("lambdaBody", convertExpression(expr.getBody().asExpressionStmt().getExpression()));
        }
        return node;
    }

    private static ObjectNode convertNameExpression(NameExpr expr) {
        incrementStat("NameExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkIdentifier");
        node.put("identName", expr.getNameAsString());
        return node;
    }

    private static ObjectNode convertLiteralExpression(LiteralExpr expr) {
        ObjectNode node = mapper.createObjectNode();
        if (expr instanceof IntegerLiteralExpr) {
            incrementStat("IntegerLiteralExpr");
            node.put("kind", "xnkIntLit");
            node.put("literalValue", ((IntegerLiteralExpr) expr).asNumber().toString());
        } else if (expr instanceof LongLiteralExpr) {
            incrementStat("LongLiteralExpr");
            node.put("kind", "xnkIntLit");
            node.put("literalValue", ((LongLiteralExpr) expr).asNumber().toString());
        } else if (expr instanceof DoubleLiteralExpr) {
            incrementStat("DoubleLiteralExpr");
            node.put("kind", "xnkFloatLit");
            node.put("literalValue", String.valueOf(((DoubleLiteralExpr) expr).asDouble()));
        } else if (expr instanceof StringLiteralExpr) {
            incrementStat("StringLiteralExpr");
            node.put("kind", "xnkStringLit");
            node.put("literalValue", ((StringLiteralExpr) expr).asString());
        } else if (expr instanceof CharLiteralExpr) {
            incrementStat("CharLiteralExpr");
            node.put("kind", "xnkCharLit");
            node.put("literalValue", String.valueOf(((CharLiteralExpr) expr).asChar()));
        } else if (expr instanceof BooleanLiteralExpr) {
            incrementStat("BooleanLiteralExpr");
            node.put("kind", "xnkBoolLit");
            node.put("boolValue", ((BooleanLiteralExpr) expr).getValue());
        } else if (expr instanceof NullLiteralExpr) {
            incrementStat("NullLiteralExpr");
            node.put("kind", "xnkNilLit");
        } else if (expr instanceof TextBlockLiteralExpr) {
            incrementStat("TextBlockLiteralExpr");
            node.put("kind", "xnkStringLit");
            node.put("literalValue", ((TextBlockLiteralExpr) expr).getValue());
            node.put("isTextBlock", true);
        }
        return node;
    }

    private static ObjectNode convertCastExpression(CastExpr expr) {
        incrementStat("CastExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkCastExpr");
        node.set("castType", convertType(expr.getType()));
        node.set("castExpr", convertExpression(expr.getExpression()));
        return node;
    }

    private static ObjectNode convertInstanceOfExpression(InstanceOfExpr expr) {
        incrementStat("InstanceOfExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkBinaryExpr");
        node.put("binaryOp", "istype");  // semantic operator for type check
        node.set("binaryLeft", convertExpression(expr.getExpression()));
        node.set("binaryRight", convertType(expr.getType()));

        // Pattern matching (Java 16+) - if supported
        try {
            java.util.Optional<?> pattern = (java.util.Optional<?>) expr.getClass().getMethod("getPattern").invoke(expr);
            if (pattern.isPresent()) {
                node.put("hasPattern", true);
            }
        } catch (Exception e) {
            // Pattern matching not supported in this JavaParser version
        }

        return node;
    }

    private static ObjectNode convertConditionalExpression(ConditionalExpr expr) {
        incrementStat("ConditionalExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkExternal_Ternary");
        node.set("extTernaryCondition", convertExpression(expr.getCondition()));
        node.set("extTernaryThen", convertExpression(expr.getThenExpr()));
        node.set("extTernaryElse", convertExpression(expr.getElseExpr()));
        return node;
    }

    private static ObjectNode convertAssignExpression(AssignExpr expr) {
        incrementStat("AssignExpr");
        String operator = expr.getOperator().asString();

        if (operator.equals("=")) {
            ObjectNode node = mapper.createObjectNode();
            node.put("kind", "xnkAsgn");
            node.set("asgnLeft", convertExpression(expr.getTarget()));
            node.set("asgnRight", convertExpression(expr.getValue()));
            return node;
        } else {
            // Compound assignment like +=, -=, etc. → model as xnkAsgn with binary expr
            // e.g., x += 1 → x = x + 1
            ObjectNode node = mapper.createObjectNode();
            node.put("kind", "xnkAsgn");
            node.set("asgnLeft", convertExpression(expr.getTarget()));
            // Build the binary expr: target op value
            ObjectNode binExpr = mapper.createObjectNode();
            binExpr.put("kind", "xnkBinaryExpr");
            binExpr.set("binaryLeft", convertExpression(expr.getTarget()));
            // Map compound operator to base operator
            String baseOp = operator.substring(0, operator.length() - 1); // remove '='
            binExpr.put("binaryOp", mapBinaryOp(baseOp));
            binExpr.set("binaryRight", convertExpression(expr.getValue()));
            node.set("asgnRight", binExpr);
            return node;
        }
    }

    private static ObjectNode convertArrayCreationExpression(ArrayCreationExpr expr) {
        incrementStat("ArrayCreationExpr");
        ObjectNode node = mapper.createObjectNode();
        // Use xnkCallExpr on an xnkArrayType for array creation with dimensions
        // Use xnkArrayLiteral for initializer-based creation
        if (expr.getInitializer().isPresent()) {
            node.put("kind", "xnkArrayLiteral");
            node.set("elements", convertArrayInitializerExpression(expr.getInitializer().get()));
        } else {
            // Array creation with dimensions: new int[5]
            node.put("kind", "xnkCallExpr");
            node.put("isConstructor", true);
            ObjectNode arrayType = mapper.createObjectNode();
            arrayType.put("kind", "xnkArrayType");
            arrayType.set("elementType", convertType(expr.getElementType()));
            node.set("callee", arrayType);
            ArrayNode dimensions = mapper.createArrayNode();
            expr.getLevels().forEach(level -> {
                level.getDimension().ifPresent(dim -> dimensions.add(convertExpression(dim)));
            });
            node.set("args", dimensions);
        }
        return node;
    }

    private static ArrayNode convertArrayInitializerExpression(ArrayInitializerExpr expr) {
        incrementStat("ArrayInitializerExpr");
        ArrayNode values = mapper.createArrayNode();
        expr.getValues().forEach(value -> values.add(convertExpression(value)));
        return values;
    }

    private static ObjectNode convertArrayAccessExpression(ArrayAccessExpr expr) {
        incrementStat("ArrayAccessExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkIndexExpr");
        node.set("indexExpr", convertExpression(expr.getName()));
        ArrayNode args = mapper.createArrayNode();
        args.add(convertExpression(expr.getIndex()));
        node.set("indexArgs", args);
        return node;
    }

    private static ObjectNode convertEnclosedExpression(EnclosedExpr expr) {
        incrementStat("EnclosedExpr");
        // Parentheses are transparent in XLang
        return convertExpression(expr.getInner());
    }

    private static ObjectNode convertMethodReferenceExpression(MethodReferenceExpr expr) {
        incrementStat("MethodReferenceExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkMethodReference");
        node.set("refObject", convertExpression(expr.getScope()));
        node.put("refMethod", expr.getIdentifier());
        return node;
    }

    private static ObjectNode convertThisExpression(ThisExpr expr) {
        incrementStat("ThisExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkThisExpr");
        expr.getTypeName().ifPresent(typeName ->
            node.put("thisType", typeName.asString()));
        return node;
    }

    private static ObjectNode convertSuperExpression(SuperExpr expr) {
        incrementStat("SuperExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkBaseExpr");
        expr.getTypeName().ifPresent(typeName ->
            node.put("baseType", typeName.asString()));
        return node;
    }

    private static ObjectNode convertTypeExpression(TypeExpr expr) {
        incrementStat("TypeExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkTypeExpr");
        node.set("typeExpr", convertType(expr.getType()));
        return node;
    }

    private static ObjectNode convertClassExpression(ClassExpr expr) {
        incrementStat("ClassExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkTypeOfExpr");
        node.set("typeOfType", convertType(expr.getType()));
        return node;
    }

    private static ObjectNode convertVariableDeclarationExpr(VariableDeclarationExpr expr) {
        incrementStat("VariableDeclarationExpr");
        // `double a = 1, b = 2;`: one declaration each, in a block (as the C#
        // parser writes it; a block that only declares adds no scope)
        if (expr.getVariables().size() > 1) {
            ObjectNode block = mapper.createObjectNode();
            block.put("kind", "xnkBlockStmt");
            ArrayNode decls = mapper.createArrayNode();
            for (VariableDeclarator v : expr.getVariables()) {
                ObjectNode d = mapper.createObjectNode();
                d.put("kind", "xnkVarDecl");
                d.put("declName", v.getNameAsString());
                d.set("declType", convertType(v.getType()));
                v.getInitializer().ifPresent(init -> d.set("initializer", convertExpression(init)));
                decls.add(d);
            }
            block.set("blockBody", decls);
            return block;
        }
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkVarDecl");

        // xlangtypes expects: declName, declType, initializer
        if (expr.getVariables().isNonEmpty()) {
            VariableDeclarator firstVar = expr.getVariables().get(0);
            node.put("declName", firstVar.getNameAsString());
            node.set("declType", convertType(firstVar.getType()));
            firstVar.getInitializer().ifPresent(init ->
                node.set("initializer", convertExpression(init)));
        }

        // Note: decorators and modifiers not in xlangtypes for xnkVarDecl
        return node;
    }

    private static ObjectNode convertSwitchExpression(SwitchExpr expr) {
        incrementStat("SwitchExpr");
        ObjectNode node = mapper.createObjectNode();
        node.put("kind", "xnkSwitchExpr");
        node.set("switchExprValue", convertExpression(expr.getSelector()));

        ArrayNode arms = mapper.createArrayNode();
        expr.getEntries().forEach(entry -> {
            ObjectNode armNode = mapper.createObjectNode();
            armNode.put("kind", "xnkSwitchArm");
            if (entry.getLabels().isNonEmpty()) {
                ArrayNode labels = mapper.createArrayNode();
                entry.getLabels().forEach(label -> labels.add(convertExpression(label)));
                armNode.set("armPatterns", labels);
            } else {
                armNode.put("isDefault", true);
            }
            // Handle switch expression body
            ArrayNode statements = mapper.createArrayNode();
            entry.getStatements().forEach(s -> statements.add(convertStatement(s)));
            armNode.set("armBody", statements);
            arms.add(armNode);
        });
        node.set("switchExprArms", arms);

        return node;
    }

    // TYPE CONVERTERS

    private static ObjectNode convertType(Type type) {
        ObjectNode node = mapper.createObjectNode();
        if (type.isClassOrInterfaceType()) {
            ClassOrInterfaceType cit = type.asClassOrInterfaceType();
            if (cit.getTypeArguments().isPresent()) {
                // `List<Integer>`, or the diamond `ArrayList<>` (no arguments:
                // the declared type supplies them)
                node.put("kind", "xnkGenericType");
                node.put("genericTypeName", cit.getNameAsString());
                ArrayNode typeArgs = mapper.createArrayNode();
                cit.getTypeArguments().get().forEach(arg -> typeArgs.add(convertType(arg)));
                node.set("genericArgs", typeArgs);
            } else {
                node.put("kind", "xnkNamedType");
                node.put("typeName", cit.getNameAsString());
            }
        } else if (type.isPrimitiveType()) {
            node.put("kind", "xnkNamedType");
            node.put("typeName", type.asPrimitiveType().asString());
        } else if (type.isVoidType()) {
            node.put("kind", "xnkNamedType");
            node.put("typeName", "void");
        } else if (type.isArrayType()) {
            node.put("kind", "xnkArrayType");
            node.set("elementType", convertType(type.asArrayType().getComponentType()));
        } else if (type.isWildcardType()) {
            WildcardType wt = type.asWildcardType();
            node.put("kind", "xnkWildcardType");
            wt.getExtendedType().ifPresent(ext ->
                node.set("upperBound", convertType(ext)));
            wt.getSuperType().ifPresent(sup ->
                node.set("lowerBound", convertType(sup)));
        } else if (type.isUnionType()) {
            node.put("kind", "xnkUnionType");
            ArrayNode unionTypes = mapper.createArrayNode();
            type.asUnionType().getElements().forEach(elem -> unionTypes.add(convertType(elem)));
            node.set("unionTypes", unionTypes);
        } else if (type.isIntersectionType()) {
            node.put("kind", "xnkIntersectionType");
            ArrayNode intersectionTypes = mapper.createArrayNode();
            type.asIntersectionType().getElements().forEach(elem -> intersectionTypes.add(convertType(elem)));
            node.set("intersectionTypes", intersectionTypes);
        } else if (type.isTypeParameter()) {
            node.put("kind", "xnkNamedType");
            node.put("typeName", type.asTypeParameter().getNameAsString());
            node.put("isTypeParameter", true);
        } else if (type.isVarType()) {
            node.put("kind", "xnkNamedType");
            node.put("typeName", "var");
            node.put("isInferred", true);
        }
        return node;
    }

    private static ArrayNode convertTypeParameters(NodeList<TypeParameter> typeParameters) {
        ArrayNode params = mapper.createArrayNode();
        typeParameters.forEach(tp -> {
            ObjectNode param = mapper.createObjectNode();
            param.put("kind", "xnkGenericParameter");
            param.put("genericParamName", tp.getNameAsString());
            if (tp.getTypeBound().isNonEmpty()) {
                ArrayNode bounds = mapper.createArrayNode();
                tp.getTypeBound().forEach(bound -> bounds.add(convertType(bound)));
                param.set("bounds", bounds);
            }
            params.add(param);
        });
        return params;
    }

    private static ArrayNode convertAnnotations(NodeList<AnnotationExpr> annotations) {
        ArrayNode annotationNodes = mapper.createArrayNode();
        annotations.forEach(ann -> {
            ObjectNode annotationNode = mapper.createObjectNode();
            annotationNode.put("kind", "xnkDecorator");
            annotationNode.put("decoratorName", ann.getNameAsString());

            if (ann instanceof NormalAnnotationExpr) {
                ArrayNode pairs = mapper.createArrayNode();
                ((NormalAnnotationExpr) ann).getPairs().forEach(pair -> {
                    ObjectNode pairNode = mapper.createObjectNode();
                    pairNode.put("key", pair.getNameAsString());
                    pairNode.set("value", convertExpression(pair.getValue()));
                    pairs.add(pairNode);
                });
                annotationNode.set("decoratorArgs", pairs);
            } else if (ann instanceof SingleMemberAnnotationExpr) {
                ArrayNode args = mapper.createArrayNode();
                args.add(convertExpression(((SingleMemberAnnotationExpr) ann).getMemberValue()));
                annotationNode.set("decoratorArgs", args);
            }
            annotationNodes.add(annotationNode);
        });
        return annotationNodes;
    }

}
