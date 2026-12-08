package transpiler.kotlin

import org.jetbrains.kotlin.cli.common.CLIConfigurationKeys
import org.jetbrains.kotlin.cli.common.messages.MessageCollector
import org.jetbrains.kotlin.cli.jvm.compiler.EnvironmentConfigFiles
import org.jetbrains.kotlin.cli.jvm.compiler.KotlinCoreEnvironment
import org.jetbrains.kotlin.com.intellij.openapi.util.Disposer
import org.jetbrains.kotlin.com.intellij.psi.PsiElement
import org.jetbrains.kotlin.config.CompilerConfiguration
import org.jetbrains.kotlin.config.CommonConfigurationKeys
import org.jetbrains.kotlin.lexer.KtTokens
import org.jetbrains.kotlin.psi.*
import org.jetbrains.kotlin.psi.psiUtil.containingClassOrObject
import org.jetbrains.kotlin.psi.psiUtil.getChildrenOfType
import org.jetbrains.kotlin.cli.jvm.compiler.NoScopeRecordCliBindingTrace
import org.jetbrains.kotlin.cli.jvm.compiler.TopDownAnalyzerFacadeForJVM
import org.jetbrains.kotlin.cli.jvm.config.addJvmClasspathRoots
import org.jetbrains.kotlin.config.JVMConfigurationKeys
import org.jetbrains.kotlin.descriptors.CallableDescriptor
import org.jetbrains.kotlin.renderer.DescriptorRenderer
import org.jetbrains.kotlin.resolve.BindingContext
import org.jetbrains.kotlin.resolve.DescriptorToSourceUtils
import org.jetbrains.kotlin.resolve.calls.util.getResolvedCall
import org.jetbrains.kotlin.resolve.calls.model.DefaultValueArgument
import org.jetbrains.kotlin.resolve.descriptorUtil.fqNameSafe
import org.jetbrains.kotlin.types.KotlinType
import kotlinx.serialization.json.*
import java.io.File

/**
 * Comprehensive Kotlin to XLang Parser
 * Converts Kotlin source code to XLang intermediate representation JSON.
 * Uses Kotlin's PSI (Program Structure Interface) for accurate parsing.
 * Supports all Kotlin language features.
 */
class KotlinToXLangParser {
    private val statistics = mutableMapOf<String, Int>()

    // The frontend's types, for what the source leaves to inference: a
    // property without a type, an expression-bodied fun. Null when the
    // analysis could not run (the file is then converted from its text alone).
    private var bindings: BindingContext? = null
    private var psi: KtPsiFactory? = null

    /** The type the compiler inferred for `decl`, as an XLang type; null if unknown. */
    private fun inferredType(decl: KtDeclaration): JsonObject? {
        val ctx = bindings ?: return null
        val d = ctx.get(BindingContext.DECLARATION_TO_DESCRIPTOR, decl) as? CallableDescriptor
            ?: return null
        return xlangType(d.returnType)
    }

    private fun xlangType(t: KotlinType?): JsonObject? {
        if (t == null || org.jetbrains.kotlin.types.error.ErrorUtils.containsErrorType(t)) return null
        val text = DescriptorRenderer.SHORT_NAMES_IN_TYPES.renderType(t)
        if (text.contains("???") || text.contains("[")) return null
        return try {
            convertTypeReference(psi!!.createType(text))
        } catch (e: Exception) {
            null
        }
    }

    /** The type the compiler inferred for expression `e`. */
    private fun typeOf(e: KtExpression): KotlinType? = bindings?.getType(e)

    companion object {
        @JvmStatic
        fun main(args: Array<String>) {
            if (args.isEmpty() || args.size > 2) {
                System.err.println("Usage: kotlin KotlinToXLangParser FILE.kt | DIR [OUTDIR]")
                System.exit(2)
            }
            val input = File(args[0])
            if (!input.exists()) {
                System.err.println("${args[0]}: no such file or directory")
                System.exit(2)
            }
            val parser = KotlinToXLangParser()
            if (input.isDirectory) {
                System.exit(parser.convertDirectory(input, File(if (args.size > 1) args[1] else args[0])))
            }
            var failed = false
            // UTF-8 whatever the platform's charset: a source's non-ASCII text
            // must reach the JSON as written
            System.setOut(java.io.PrintStream(java.io.FileOutputStream(java.io.FileDescriptor.out), true, "UTF-8"))
            parser.convertAll(listOf(input)) { _, result ->
                result.fold({ println(it) }, {
                    System.err.println("${args[0]}: ${reason(it)}")
                    failed = true
                })
            }
            parser.printStatistics()
            if (failed) System.exit(1)
        }

        /** A hidden, dependency or build output directory: not entered (src/parsers/README.md). */
        private fun skippedDir(name: String) =
            (name.startsWith(".") && name != "." && name != "..") ||
                name in setOf("node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__")

        private fun reason(e: Throwable) =
            (e.message?.takeIf { it.isNotEmpty() } ?: e.javaClass.simpleName).replace('\n', ' ')
    }

    /** Every .kt file under dir, each to out/REL.xljs. A file that fails is
     *  logged and counted; the run goes on. Returns the exit status. */
    fun convertDirectory(dir: File, out: File): Int {
        val files = dir.walkTopDown()
            .onEnter { it == dir || !skippedDir(it.name) }
            .filter { it.isFile && it.name.endsWith(".kt") }
            .sortedBy { it.relativeTo(dir).path }
            .toList()
        val failures = mutableListOf<String>()
        convertAll(files) { f, result ->
            val rel = f.relativeTo(dir).path
            try {
                val json = result.getOrThrow()
                val dest = File(out, rel.removeSuffix(".kt") + ".xljs")
                dest.parentFile?.mkdirs()
                dest.writeText(json)
            } catch (e: Throwable) {
                val msg = "$rel: ${reason(e)}"
                System.err.println("FAIL $msg")
                failures.add(msg)
            }
        }
        System.err.println("${files.size} files: ${files.size - failures.size} converted, ${failures.size} failed")
        failures.forEach { System.err.println("  $it") }
        return if (failures.isEmpty()) 0 else 1
    }

    private fun incrementStat(key: String) {
        statistics[key] = statistics.getOrDefault(key, 0) + 1
    }

    private fun printStatistics() {
        if (statistics.isNotEmpty()) {
            System.err.println("\nKotlin AST Node Statistics:")
            System.err.println("============================")
            statistics.entries.sortedBy { it.key }.forEach { (key, count) ->
                System.err.println("${key.padEnd(35)}: $count")
            }
            System.err.println("----------------------------")
            System.err.println("Total node types: ${statistics.size}")
        }
    }

    /** Converts `files`, handing each its XLang text or its failure. One
     *  compiler environment for all of them, analysed together, so a type
     *  from another file resolves. A file with a syntax error fails alone:
     *  the PSI parses past errors, and what it recovered is not the program. */
    fun convertAll(files: List<File>, each: (File, Result<String>) -> Unit) {
        val disposable = Disposer.newDisposable()
        try {
            val configuration = CompilerConfiguration().apply {
                put(CLIConfigurationKeys.MESSAGE_COLLECTOR_KEY, MessageCollector.NONE)
                put(CommonConfigurationKeys.MODULE_NAME, "main")
                put(JVMConfigurationKeys.JDK_HOME, File(System.getProperty("java.home")))
                // the stdlib this parser runs with, so `String`, `listOf` resolve
                val stdlib = kotlin.Unit::class.java.protectionDomain?.codeSource?.location
                if (stdlib != null) addJvmClasspathRoots(listOf(File(stdlib.toURI())))
            }
            val environment = KotlinCoreEnvironment.createForProduction(
                disposable,
                configuration,
                EnvironmentConfigFiles.JVM_CONFIG_FILES
            )
            val psiFactory = KtPsiFactory(environment.project)
            psi = psiFactory
            val parsed = files.map { f ->
                f to runCatching {
                    val text = f.readText()
                    val ktFile = psiFactory.createFile(f.name, text)
                    val err = org.jetbrains.kotlin.com.intellij.psi.util.PsiTreeUtil.findChildOfType(
                        ktFile, org.jetbrains.kotlin.com.intellij.psi.PsiErrorElement::class.java)
                    if (err != null) {
                        val before = text.substring(0, err.textOffset)
                        val line = before.count { it == '\n' } + 1
                        val col = err.textOffset - before.lastIndexOf('\n')
                        throw Exception("syntax error at $line:$col: ${err.errorDescription}")
                    }
                    ktFile
                }
            }
            val good = parsed.mapNotNull { it.second.getOrNull() }
            bindings = try {
                TopDownAnalyzerFacadeForJVM.analyzeFilesWithJavaIntegration(
                    environment.project, good, NoScopeRecordCliBindingTrace(),
                    configuration, environment::createPackagePartProvider
                ).bindingContext
            } catch (e: Throwable) {
                System.err.println("warning: type analysis failed (${e.javaClass.simpleName}); " +
                                   "inferred types are left out")
                null
            }
            val pretty = Json { prettyPrint = true }
            for ((f, r) in parsed) {
                each(f, r.mapCatching { ktFile ->
                    pretty.encodeToString(JsonObject.serializer(), convertFile(ktFile, f.name))
                })
            }
        } finally {
            Disposer.dispose(disposable)
        }
    }

    // ============================================================================
    // FILE & TOP-LEVEL CONVERSION
    // ============================================================================

    private fun convertFile(ktFile: KtFile, fileName: String): JsonObject {
        incrementStat("KtFile")
        return buildJsonObject {
            put("kind", "xnkFile")
            put("fileName", fileName)
            put("sourceLang", "kotlin")

            // Package declaration
            ktFile.packageDirective?.let { pkg ->
                if (pkg.fqName.asString().isNotEmpty()) {
                    incrementStat("PackageDirective")
                    put("packageDecl", buildJsonObject {
                        put("kind", "xnkNamespace")
                        put("namespaceName", pkg.fqName.asString())
                    })
                }
            }

            // Top-level declarations, the imports first (XLang has no
            // separate import list)
            putJsonArray("moduleDecls") {
                ktFile.importDirectives.forEach { imp ->
                    add(convertImport(imp))
                }
                ktFile.declarations.forEach { decl ->
                    add(convertDeclaration(decl))
                }
            }
        }
    }

    private fun convertImport(import: KtImportDirective): JsonObject {
        incrementStat("KtImportDirective")
        return buildJsonObject {
            put("kind", "xnkImport")
            put("importPath", import.importedFqName?.asString() ?: "")
            import.aliasName?.let { put("importAlias", it) }
            if (import.isAllUnder) {
                put("importKind", "ikNamespace")
            }
        }
    }

    // ============================================================================
    // DECLARATION CONVERSION
    // ============================================================================

    private fun convertDeclaration(decl: KtDeclaration): JsonObject {
        return when (decl) {
            is KtClass -> convertClass(decl)
            is KtObjectDeclaration -> convertObject(decl)
            is KtNamedFunction -> convertFunction(decl)
            is KtProperty -> convertProperty(decl)
            is KtTypeAlias -> convertTypeAlias(decl)
            is KtDestructuringDeclaration -> convertDestructuringDeclaration(decl)
            is KtScript -> convertScript(decl)
            is KtClassInitializer -> convertClassInitializer(decl)
            is KtSecondaryConstructor -> convertSecondaryConstructor(decl)
            is KtEnumEntry -> convertEnumEntry(decl)
            else -> {
                incrementStat("UnknownDeclaration_${decl::class.simpleName}")
                buildJsonObject {
                    put("kind", "xnkUnknown")
                    put("unknownData", "Unknown declaration: ${decl::class.simpleName}")
                }
            }
        }
    }

    private fun convertClass(cls: KtClass): JsonObject {
        val kind = when {
            cls.isInterface() -> {
                incrementStat("KtInterface")
                "xnkInterfaceDecl"
            }
            cls.isEnum() -> {
                incrementStat("KtEnumClass")
                "xnkEnumDecl"
            }
            cls.isAnnotation() -> {
                incrementStat("KtAnnotationClass")
                "xnkInterfaceDecl" // Annotations are special interfaces
            }
            else -> {
                incrementStat("KtClass")
                "xnkClassDecl"
            }
        }

        return buildJsonObject {
            put("kind", kind)

            if (kind == "xnkEnumDecl") {
                put("enumName", cls.name ?: "")
                putJsonArray("enumMembers") {
                    cls.declarations.filterIsInstance<KtEnumEntry>().forEach { entry ->
                        add(convertEnumEntry(entry))
                    }
                }
                // Non-enum members
                val nonEnumMembers = cls.declarations.filter { it !is KtEnumEntry }
                if (nonEnumMembers.isNotEmpty()) {
                    putJsonArray("members") {
                        nonEnumMembers.forEach { add(convertDeclaration(it)) }
                    }
                }
            } else {
                put("typeNameDecl", cls.name ?: "")

                // Base types (superclass and interfaces)
                val baseTypes = mutableListOf<JsonObject>()
                cls.superTypeListEntries.forEach { entry ->
                    baseTypes.add(convertSuperTypeEntry(entry))
                }
                if (baseTypes.isNotEmpty()) {
                    putJsonArray("baseTypes") {
                        baseTypes.forEach { add(it) }
                    }
                }

                // Members
                putJsonArray("members") {
                    // a `val`/`var` constructor parameter is also a field
                    cls.primaryConstructor?.valueParameters?.filter { it.hasValOrVar() }?.forEach { param ->
                        add(buildJsonObject {
                            put("kind", "xnkFieldDecl")
                            put("fieldName", param.name ?: "")
                            param.typeReference?.let { put("fieldType", convertTypeReference(it)) }
                            put("fieldIsStatic", false)
                            put("fieldIsFinal", !param.isMutable)
                        })
                    }
                    // Primary constructor
                    cls.primaryConstructor?.let { add(convertPrimaryConstructor(it, cls)) }

                    // Class body declarations (init blocks are the primary constructor's body)
                    cls.body?.declarations?.forEach { member ->
                        if (member is KtObjectDeclaration && member.isCompanion()) {
                            // a companion's members are the class's statics
                            member.body?.declarations?.forEach { add(convertDeclaration(it)) }
                        } else if (cls.primaryConstructor == null || member !is KtClassInitializer) {
                            add(convertDeclaration(member))
                        }
                    }
                }
            }

            // Type parameters
            if (cls.typeParameters.isNotEmpty()) {
                putJsonArray("typeParameters") {
                    cls.typeParameters.forEach { add(convertTypeParameter(it)) }
                }
            }

            // Annotations
            val annotations = cls.annotationEntries
            if (annotations.isNotEmpty()) {
                putJsonArray("decorators") {
                    annotations.forEach { add(convertAnnotation(it)) }
                }
            }

            // Modifiers

            // Kotlin-specific class modifiers: XLang spells abstract; `data`,
            // `sealed`, `inner`, `value`, `inline` and `open` have no field
            if (cls.hasModifier(KtTokens.ABSTRACT_KEYWORD)) put("typeIsAbstract", true)
        }
    }

    private fun convertObject(obj: KtObjectDeclaration): JsonObject {
        incrementStat("KtObjectDeclaration")
        return buildJsonObject {
            put("kind", "xnkClassDecl")
            put("typeNameDecl", obj.name ?: "")
            put("isObject", true)

            if (obj.isCompanion()) {
                put("isCompanion", true)
            }

            // Base types
            val baseTypes = mutableListOf<JsonObject>()
            obj.superTypeListEntries.forEach { entry ->
                baseTypes.add(convertSuperTypeEntry(entry))
            }
            if (baseTypes.isNotEmpty()) {
                putJsonArray("baseTypes") {
                    baseTypes.forEach { add(it) }
                }
            }

            // Members
            putJsonArray("members") {
                obj.body?.declarations?.forEach { member ->
                    add(convertDeclaration(member))
                }
            }

            // Annotations
            val annotations = obj.annotationEntries
            if (annotations.isNotEmpty()) {
                putJsonArray("decorators") {
                    annotations.forEach { add(convertAnnotation(it)) }
                }
            }
        }
    }

    private fun convertPrimaryConstructor(ctor: KtPrimaryConstructor, cls: KtClass): JsonObject {
        incrementStat("KtPrimaryConstructor")
        return buildJsonObject {
            put("kind", "xnkConstructorDecl")

            putJsonArray("constructorParams") {
                ctor.valueParameters.forEach { param ->
                    add(convertParameter(param))
                }
            }

            // the property parameters are stored, then the init blocks run
            val initBlocks = cls.body?.declarations?.filterIsInstance<KtClassInitializer>() ?: emptyList()
            put("constructorBody", buildJsonObject {
                put("kind", "xnkBlockStmt")
                putJsonArray("blockBody") {
                    ctor.valueParameters.filter { it.hasValOrVar() }.forEach { param ->
                        add(buildJsonObject {
                            put("kind", "xnkAsgn")
                            put("asgnLeft", buildJsonObject {
                                put("kind", "xnkMemberAccessExpr")
                                put("memberExpr", buildJsonObject { put("kind", "xnkThisExpr") })
                                put("memberName", param.name ?: "")
                            })
                            put("asgnRight", buildJsonObject {
                                put("kind", "xnkIdentifier")
                                put("identName", param.name ?: "")
                            })
                        })
                    }
                    initBlocks.forEach { init ->
                        add(convertBlockExpression(init.body as? KtBlockExpression))
                    }
                }
            })

            // Annotations
            val annotations = ctor.annotationEntries
            if (annotations.isNotEmpty()) {
                putJsonArray("decorators") {
                    annotations.forEach { add(convertAnnotation(it)) }
                }
            }
        }
    }

    private fun convertSecondaryConstructor(ctor: KtSecondaryConstructor): JsonObject {
        incrementStat("KtSecondaryConstructor")
        return buildJsonObject {
            put("kind", "xnkConstructorDecl")

            putJsonArray("constructorParams") {
                ctor.valueParameters.forEach { param ->
                    add(convertParameter(param))
                }
            }

            // Delegation call (this/super)
            ctor.getDelegationCall()?.let { delegation ->
                putJsonArray("constructorInitializers") {
                    add(buildJsonObject {
                        put("kind", if (delegation.isCallToThis) "xnkThisCall" else "xnkBaseCall")
                        putJsonArray("arguments") {
                            delegation.valueArguments.forEach { arg ->
                                add(convertValueArgument(arg))
                            }
                        }
                    })
                }
            }

            // Body
            ctor.bodyExpression?.let { body ->
                put("constructorBody", convertBlockExpression(body as? KtBlockExpression))
            } ?: put("constructorBody", buildJsonObject {
                put("kind", "xnkBlockStmt")
                putJsonArray("blockBody") { }
            })
        }
    }

    private fun convertClassInitializer(init: KtClassInitializer): JsonObject {
        incrementStat("KtClassInitializer")
        return buildJsonObject {
            put("kind", "xnkBlockStmt")
            (init.body as? KtBlockExpression)?.let { block ->
                putJsonArray("blockBody") {
                    block.statements.forEach { stmt ->
                        add(convertExpression(stmt))
                    }
                }
            }
        }
    }

    private fun convertEnumEntry(entry: KtEnumEntry): JsonObject {
        incrementStat("KtEnumEntry")
        return buildJsonObject {
            put("kind", "xnkEnumMember")
            put("enumMemberName", entry.name ?: "")

            // Constructor arguments
            val args = entry.initializerList?.initializers
            if (!args.isNullOrEmpty()) {
                putJsonArray("arguments") {
                    args.filterIsInstance<KtSuperTypeCallEntry>().forEach { call ->
                        call.valueArguments.forEach { arg ->
                            add(convertValueArgument(arg))
                        }
                    }
                }
            }

            // Enum entry body
            entry.body?.let { body ->
                putJsonArray("classBody") {
                    body.declarations.forEach { decl ->
                        add(convertDeclaration(decl))
                    }
                }
            }
        }
    }

    private fun convertFunction(func: KtNamedFunction): JsonObject {
        incrementStat("KtNamedFunction")

        // Check if it's an extension function
        val isExtension = func.receiverTypeReference != null

        return buildJsonObject {
            if (isExtension) {
                put("kind", "xnkExternal_ExtensionMethod")
                put("extExtMethodName", func.name ?: "")

                // Parameters including receiver
                putJsonArray("extExtMethodParams") {
                    // First param is the receiver type
                    add(buildJsonObject {
                        put("kind", "xnkParameter")
                        put("paramName", "this")
                        put("paramType", convertTypeReference(func.receiverTypeReference!!))
                        put("isReceiver", true)
                    })
                    func.valueParameters.forEach { param ->
                        add(convertParameter(param))
                    }
                }

                // Return type
                func.typeReference?.let {
                    put("extExtMethodReturnType", convertTypeReference(it))
                }

                // Body
                func.bodyExpression?.let { body ->
                    put("extExtMethodBody", convertFunctionBody(body))
                }

                put("extExtMethodIsStatic", true)
                put("extExtMethodVisibility", getVisibility(func))
            } else {
                put("kind", "xnkFuncDecl")
                put("funcName", func.name ?: "")

                putJsonArray("params") {
                    func.valueParameters.forEach { param ->
                        add(convertParameter(param))
                    }
                }

                val rt = func.typeReference?.let { convertTypeReference(it) }
                    ?: if (func.hasBlockBody()) null else inferredType(func)
                rt?.let { put("returnType", it) }

                func.bodyExpression?.let { body ->
                    put("body", convertFunctionBody(body))
                }

                put("funcIsStatic", func.containingClassOrObject is KtObjectDeclaration)
                put("funcVisibility", getVisibility(func))
            }

            // Type parameters
            if (func.typeParameters.isNotEmpty()) {
                putJsonArray("typeParameters") {
                    func.typeParameters.forEach { add(convertTypeParameter(it)) }
                }
            }

            // Annotations
            val annotations = func.annotationEntries
            if (annotations.isNotEmpty()) {
                putJsonArray("decorators") {
                    annotations.forEach { add(convertAnnotation(it)) }
                }
            }

            // Kotlin-specific. `inline`, `infix`, `operator`, `tailrec` and
            // `external` change how a call is written or compiled, not what
            // it means; XLang has no field for them
            if (func.hasModifier(KtTokens.SUSPEND_KEYWORD)) put("isAsync", true)
        }
    }

    private fun convertFunctionBody(body: KtExpression): JsonObject {
        return when (body) {
            is KtBlockExpression -> convertBlockExpression(body)
            else -> {
                // Expression body: fun foo() = expr
                buildJsonObject {
                    put("kind", "xnkBlockStmt")
                    putJsonArray("blockBody") {
                        add(buildJsonObject {
                            put("kind", "xnkReturnStmt")
                            put("returnExpr", convertExpression(body))
                        })
                    }
                }
            }
        }
    }

    private fun convertProperty(prop: KtProperty): JsonObject {
        incrementStat("KtProperty")

        // Check if it's an extension property
        val isExtension = prop.receiverTypeReference != null

        if (isExtension) {
            return buildJsonObject {
                put("kind", "xnkExternal_Property")
                put("extPropName", prop.name ?: "")

                prop.typeReference?.let {
                    put("extPropType", convertTypeReference(it))
                }

                // Getter
                prop.getter?.let { getter ->
                    put("extPropGetter", convertPropertyAccessor(getter))
                }

                // Setter
                prop.setter?.let { setter ->
                    put("extPropSetter", convertPropertyAccessor(setter))
                }

                put("isExtension", true)
                put("receiverType", convertTypeReference(prop.receiverTypeReference!!))
            }
        }

        // Check if it has custom accessors (property)
        val hasCustomAccessors = prop.getter != null || prop.setter != null

        if (hasCustomAccessors) {
            return buildJsonObject {
                put("kind", "xnkExternal_Property")
                put("extPropName", prop.name ?: "")

                prop.typeReference?.let {
                    put("extPropType", convertTypeReference(it))
                }

                prop.getter?.let { getter ->
                    put("extPropGetter", convertPropertyAccessor(getter))
                }

                prop.setter?.let { setter ->
                    put("extPropSetter", convertPropertyAccessor(setter))
                }
            }
        }

        // A property of a class is a field; one of an `object` (or companion) a static
        val owner = prop.containingClassOrObject
        if (owner != null && !prop.isLocal) {
            return buildJsonObject {
                put("kind", "xnkFieldDecl")
                put("fieldName", prop.name ?: "")
                (prop.typeReference?.let { convertTypeReference(it) } ?: inferredType(prop))
                    ?.let { put("fieldType", it) }
                prop.initializer?.let { put("fieldInitializer", convertExpression(it)) }
                put("fieldIsStatic", owner is KtObjectDeclaration)
                put("fieldIsFinal", !prop.isVar)
                put("fieldIsPrivate", prop.hasModifier(KtTokens.PRIVATE_KEYWORD))
                put("fieldIsPublic", !prop.hasModifier(KtTokens.PRIVATE_KEYWORD) &&
                                     !prop.hasModifier(KtTokens.PROTECTED_KEYWORD))
            }
        }

        // Simple variable/constant
        return buildJsonObject {
            put("kind", if (prop.isVar) "xnkVarDecl" else if (prop.hasModifier(KtTokens.CONST_KEYWORD)) "xnkConstDecl" else "xnkLetDecl")
            put("declName", prop.name ?: "")

            (prop.typeReference?.let { convertTypeReference(it) } ?: inferredType(prop))
                ?.let { put("declType", it) }

            prop.initializer?.let {
                put("initializer", convertExpression(it))
            }

            // Delegated property
            prop.delegateExpression?.let { delegate ->
                put("delegate", convertExpression(delegate))
            }

            // Annotations
            val annotations = prop.annotationEntries
            if (annotations.isNotEmpty()) {
                putJsonArray("decorators") {
                    annotations.forEach { add(convertAnnotation(it)) }
                }
            }

            // Kotlin-specific
            if (prop.hasModifier(KtTokens.LATEINIT_KEYWORD)) put("isLateinit", true)
        }
    }

    private fun convertPropertyAccessor(accessor: KtPropertyAccessor): JsonObject {
        incrementStat("KtPropertyAccessor")
        return buildJsonObject {
            put("kind", if (accessor.isGetter) "xnkFuncDecl" else "xnkFuncDecl")
            put("funcName", if (accessor.isGetter) "get" else "set")

            if (!accessor.isGetter) {
                putJsonArray("params") {
                    accessor.parameter?.let { param ->
                        add(convertParameter(param))
                    } ?: add(buildJsonObject {
                        put("kind", "xnkParameter")
                        put("paramName", "value")
                    })
                }
            } else {
                putJsonArray("params") { }
            }

            accessor.bodyExpression?.let { body ->
                put("body", convertFunctionBody(body))
            }
        }
    }

    private fun convertTypeAlias(alias: KtTypeAlias): JsonObject {
        incrementStat("KtTypeAlias")
        return buildJsonObject {
            put("kind", "xnkTypeAlias")
            put("aliasName", alias.name ?: "")
            alias.getTypeReference()?.let {
                put("aliasTarget", convertTypeReference(it))
            }

            if (alias.typeParameters.isNotEmpty()) {
                putJsonArray("typeParameters") {
                    alias.typeParameters.forEach { add(convertTypeParameter(it)) }
                }
            }
        }
    }

    private fun convertDestructuringDeclaration(decl: KtDestructuringDeclaration): JsonObject {
        incrementStat("KtDestructuringDeclaration")
        return buildJsonObject {
            // positional: `val (a, b) = x` reads x.component1(), x.component2()
            put("kind", "xnkExternal_Destructure")
            put("extDestructKind", "tuple")

            decl.initializer?.let {
                put("extDestructSource", convertExpression(it))
            }

            putJsonArray("extDestructVars") {
                decl.entries.forEach { entry ->
                    add(JsonPrimitive(entry.name ?: "_"))
                }
            }
        }
    }

    private fun convertScript(script: KtScript): JsonObject {
        incrementStat("KtScript")
        return buildJsonObject {
            put("kind", "xnkBlockStmt")
            putJsonArray("blockBody") {
                script.blockExpression.statements.forEach { stmt ->
                    add(convertExpression(stmt))
                }
            }
        }
    }

    // ============================================================================
    // STATEMENT CONVERSION
    // ============================================================================

    private fun convertStatement(stmt: KtExpression): JsonObject {
        return convertExpression(stmt)
    }

    private fun convertBlockExpression(block: KtBlockExpression?): JsonObject {
        incrementStat("KtBlockExpression")
        return buildJsonObject {
            put("kind", "xnkBlockStmt")
            putJsonArray("blockBody") {
                block?.statements?.forEach { stmt ->
                    add(convertExpression(stmt))
                }
            }
        }
    }

    // ============================================================================
    // EXPRESSION CONVERSION
    // ============================================================================

    private fun convertExpression(expr: KtExpression?): JsonObject {
        if (expr == null) {
            return buildJsonObject { put("kind", "xnkNilLit") }
        }

        return when (expr) {
            // Literals
            is KtConstantExpression -> convertConstantExpression(expr)
            is KtStringTemplateExpression -> convertStringTemplate(expr)

            // References
            is KtNameReferenceExpression -> convertNameReference(expr)
            is KtThisExpression -> convertThisExpression(expr)
            is KtSuperExpression -> convertSuperExpression(expr)

            // Operators
            is KtBinaryExpression -> convertBinaryExpression(expr)
            is KtUnaryExpression -> convertUnaryExpression(expr)
            is KtBinaryExpressionWithTypeRHS -> convertBinaryExpressionWithType(expr)
            is KtIsExpression -> convertIsExpression(expr)

            // Control flow
            is KtIfExpression -> convertIfExpression(expr)
            is KtWhenExpression -> convertWhenExpression(expr)
            is KtWhileExpression -> convertWhileExpression(expr)
            is KtDoWhileExpression -> convertDoWhileExpression(expr)
            is KtForExpression -> convertForExpression(expr)
            is KtTryExpression -> convertTryExpression(expr)

            // Jump expressions
            is KtReturnExpression -> convertReturnExpression(expr)
            is KtBreakExpression -> convertBreakExpression(expr)
            is KtContinueExpression -> convertContinueExpression(expr)
            is KtThrowExpression -> convertThrowExpression(expr)

            // Calls and access
            is KtCallExpression -> convertCallExpression(expr)
            is KtDotQualifiedExpression -> convertDotQualifiedExpression(expr)
            is KtSafeQualifiedExpression -> convertSafeQualifiedExpression(expr)
            is KtArrayAccessExpression -> convertArrayAccessExpression(expr)

            // Lambdas and anonymous
            is KtLambdaExpression -> convertLambdaExpression(expr)
            is KtAnonymousInitializer -> convertAnonymousInitializer(expr)
            is KtObjectLiteralExpression -> convertObjectLiteral(expr)
            is KtCallableReferenceExpression -> convertCallableReference(expr)

            // Collections
            is KtCollectionLiteralExpression -> convertCollectionLiteral(expr)

            // Other
            is KtParenthesizedExpression -> convertExpression(expr.expression)
            is KtBlockExpression -> convertBlockExpression(expr)
            is KtProperty -> convertProperty(expr)
            is KtDestructuringDeclaration -> convertDestructuringDeclaration(expr)
            is KtLabeledExpression -> convertLabeledExpression(expr)
            is KtAnnotatedExpression -> convertAnnotatedExpression(expr)
            is KtClassLiteralExpression -> convertClassLiteral(expr)
            is KtDoubleColonExpression -> convertDoubleColonExpression(expr)

            else -> {
                incrementStat("UnknownExpression_${expr::class.simpleName}")
                buildJsonObject {
                    put("kind", "xnkUnknown")
                    put("unknownData", "Unknown expression: ${expr::class.simpleName}")
                }
            }
        }
    }

    private fun convertConstantExpression(expr: KtConstantExpression): JsonObject {
        incrementStat("KtConstantExpression")
        val text = expr.text
        val elementType = expr.node.elementType

        return buildJsonObject {
            // by name: the node's type is the stub element type, not KtNodeTypes'
            when (elementType.toString()) {
                "INTEGER_CONSTANT" -> {
                    put("kind", "xnkIntLit")
                    put("literalValue", text.replace("_", "").removeSuffix("L").removeSuffix("l")
                        .removeSuffix("U").removeSuffix("u").removeSuffix("UL").removeSuffix("ul"))
                }
                "FLOAT_CONSTANT" -> {
                    put("kind", "xnkFloatLit")
                    put("literalValue", text.replace("_", "").removeSuffix("f").removeSuffix("F"))
                }
                "CHARACTER_CONSTANT" -> {
                    put("kind", "xnkCharLit")
                    put("literalValue", text.removeSurrounding("'"))
                }
                "BOOLEAN_CONSTANT" -> {
                    put("kind", "xnkBoolLit")
                    put("boolValue", text == "true")
                }
                "NULL" -> {
                    put("kind", "xnkNilLit")
                }
                else -> {
                    put("kind", "xnkStringLit")
                    put("literalValue", text)
                }
            }
        }
    }

    private fun convertStringTemplate(expr: KtStringTemplateExpression): JsonObject {
        incrementStat("KtStringTemplateExpression")

        val entries = expr.entries
        if (entries.all { it is KtLiteralStringTemplateEntry }) {
            // Simple string literal
            return buildJsonObject {
                put("kind", "xnkStringLit")
                put("literalValue", entries.joinToString("") {
                    (it as KtLiteralStringTemplateEntry).text
                })
                if (expr.text.startsWith("\"\"\"")) {
                    put("isRaw", true)
                }
            }
        }

        // String interpolation
        return buildJsonObject {
            put("kind", "xnkExternal_StringInterp")
            putJsonArray("extInterpParts") {
                entries.forEach { entry ->
                    when (entry) {
                        is KtLiteralStringTemplateEntry -> {
                            add(buildJsonObject {
                                put("kind", "xnkStringLit")
                                put("literalValue", entry.text)
                            })
                        }
                        is KtSimpleNameStringTemplateEntry -> {
                            add(buildJsonObject {
                                put("kind", "xnkIdentifier")
                                put("identName", entry.expression?.text ?: "")
                            })
                        }
                        is KtBlockStringTemplateEntry -> {
                            add(convertExpression(entry.expression))
                        }
                        is KtEscapeStringTemplateEntry -> {
                            add(buildJsonObject {
                                put("kind", "xnkStringLit")
                                put("literalValue", entry.unescapedValue)
                            })
                        }
                    }
                }
            }
            putJsonArray("extInterpIsExpr") {
                entries.forEach { entry ->
                    add(JsonPrimitive(entry !is KtLiteralStringTemplateEntry && entry !is KtEscapeStringTemplateEntry))
                }
            }
        }
    }

    private fun convertNameReference(expr: KtNameReferenceExpression): JsonObject {
        incrementStat("KtNameReferenceExpression")
        return buildJsonObject {
            put("kind", "xnkIdentifier")
            put("identName", expr.getReferencedName())
        }
    }

    private fun convertThisExpression(expr: KtThisExpression): JsonObject {
        incrementStat("KtThisExpression")
        return buildJsonObject {
            put("kind", "xnkThisExpr")
            expr.getLabelName()?.let { put("thisLabel", it) }
        }
    }

    private fun convertSuperExpression(expr: KtSuperExpression): JsonObject {
        incrementStat("KtSuperExpression")
        return buildJsonObject {
            put("kind", "xnkBaseExpr")
            expr.superTypeQualifier?.let { put("baseType", it.text) }
            expr.getLabelName()?.let { put("baseLabel", it) }
        }
    }

    private fun convertBinaryExpression(expr: KtBinaryExpression): JsonObject {
        incrementStat("KtBinaryExpression")

        val operatorToken = expr.operationToken
        val operatorText = expr.operationReference.text

        // Handle assignment
        if (operatorToken == KtTokens.EQ) {
            return buildJsonObject {
                put("kind", "xnkAsgn")
                put("asgnLeft", convertExpression(expr.left))
                put("asgnRight", convertExpression(expr.right))
            }
        }

        // Handle elvis operator
        if (operatorToken == KtTokens.ELVIS) {
            return buildJsonObject {
                put("kind", "xnkExternal_NullCoalesce")
                put("extNullCoalesceLeft", convertExpression(expr.left))
                put("extNullCoalesceRight", convertExpression(expr.right))
            }
        }

        // Handle range operators
        val exclusive = operatorToken == KtTokens.RANGE_UNTIL || operatorText == "until"
        if (operatorToken == KtTokens.RANGE || exclusive) {
            // XLang's range is inclusive: `a until b` is `a..(b - 1)`
            return buildJsonObject {
                put("kind", "xnkBinaryExpr")
                put("binaryLeft", convertExpression(expr.left))
                put("binaryOp", "range")
                if (exclusive) {
                    put("binaryRight", buildJsonObject {
                        put("kind", "xnkBinaryExpr")
                        put("binaryLeft", convertExpression(expr.right))
                        put("binaryOp", "sub")
                        put("binaryRight", buildJsonObject {
                            put("kind", "xnkIntLit")
                            put("literalValue", "1")
                        })
                    })
                } else {
                    put("binaryRight", convertExpression(expr.right))
                }
            }
        }

        // `a to b`: a Pair, read as a two-element tuple
        if (operatorText == "to") {
            return buildJsonObject {
                put("kind", "xnkTupleExpr")
                putJsonArray("elements") {
                    add(convertExpression(expr.left))
                    add(convertExpression(expr.right))
                }
            }
        }

        // Handle in/!in operators
        if (operatorToken == KtTokens.IN_KEYWORD || operatorToken == KtTokens.NOT_IN) {
            return buildJsonObject {
                put("kind", "xnkBinaryExpr")
                put("binaryLeft", convertExpression(expr.left))
                put("binaryOp", if (operatorToken == KtTokens.IN_KEYWORD) "in" else "notin")
                put("binaryRight", convertExpression(expr.right))
            }
        }

        return buildJsonObject {
            put("kind", "xnkBinaryExpr")
            put("binaryLeft", convertExpression(expr.left))
            put("binaryOp", mapBinaryOperator(operatorText))
            put("binaryRight", convertExpression(expr.right))
        }
    }

    private fun mapBinaryOperator(op: String): String {
        return when (op) {
            "+" -> "add"
            "-" -> "sub"
            "*" -> "mul"
            "/" -> "div"
            "%" -> "mod"
            "+=" -> "adda"
            "-=" -> "suba"
            "*=" -> "mula"
            "/=" -> "diva"
            "%=" -> "moda"
            "==" -> "eq"
            "!=" -> "neq"
            "===" -> "is"
            "!==" -> "isnot"
            "<" -> "lt"
            "<=" -> "le"
            ">" -> "gt"
            ">=" -> "ge"
            "&&" -> "and"
            "||" -> "or"
            "&" -> "bitand"
            "|" -> "bitor"
            "^" -> "bitxor"
            "shl" -> "shl"
            "shr" -> "shr"
            "ushr" -> "shru"
            "and" -> "bitand"
            "or" -> "bitor"
            "xor" -> "bitxor"
            else -> op
        }
    }

    private fun convertUnaryExpression(expr: KtUnaryExpression): JsonObject {
        incrementStat("KtUnaryExpression")

        val operatorToken = expr.operationToken
        val operatorText = expr.operationReference.text
        val isPrefix = expr is KtPrefixExpression

        // Handle not-null assertion
        if (operatorToken == KtTokens.EXCLEXCL) {
            return buildJsonObject {
                put("kind", "xnkUnaryExpr")
                put("unaryOp", "notnull")
                put("unaryOperand", convertExpression(expr.baseExpression))
            }
        }

        return buildJsonObject {
            put("kind", "xnkUnaryExpr")
            put("unaryOp", mapUnaryOperator(operatorText, isPrefix))
            put("unaryOperand", convertExpression(expr.baseExpression))
        }
    }

    private fun mapUnaryOperator(op: String, isPrefix: Boolean): String {
        return when (op) {
            "-" -> "neg"
            "+" -> "pos"
            "!" -> "not"
            "++" -> if (isPrefix) "preinc" else "postinc"
            "--" -> if (isPrefix) "predec" else "postdec"
            else -> op
        }
    }

    private fun convertBinaryExpressionWithType(expr: KtBinaryExpressionWithTypeRHS): JsonObject {
        incrementStat("KtBinaryExpressionWithTypeRHS")

        val operationToken = expr.operationReference.getReferencedNameElementType()

        return when (operationToken) {
            KtTokens.AS_KEYWORD -> {
                buildJsonObject {
                    put("kind", "xnkCastExpr")
                    put("castExpr", convertExpression(expr.left))
                    put("castType", convertTypeReference(expr.right!!))
                }
            }
            KtTokens.AS_SAFE -> {
                buildJsonObject {
                    put("kind", "xnkCastExpr")
                    put("castExpr", convertExpression(expr.left))
                    put("castType", convertTypeReference(expr.right!!))
                    put("isSafe", true)
                }
            }
            KtTokens.COLON -> {
                buildJsonObject {
                    put("kind", "xnkTypeAssertion")
                    put("assertExpr", convertExpression(expr.left))
                    put("assertType", convertTypeReference(expr.right!!))
                }
            }
            else -> {
                buildJsonObject {
                    put("kind", "xnkBinaryExpr")
                    put("binaryLeft", convertExpression(expr.left))
                    put("binaryOp", operationToken.toString())
                    put("binaryRight", convertTypeReference(expr.right!!))
                }
            }
        }
    }

    private fun convertIsExpression(expr: KtIsExpression): JsonObject {
        incrementStat("KtIsExpression")
        return buildJsonObject {
            put("kind", "xnkBinaryExpr")
            put("binaryLeft", convertExpression(expr.leftHandSide))
            put("binaryOp", if (expr.isNegated) "isnot" else "istype")
            put("binaryRight", convertTypeReference(expr.typeReference!!))
        }
    }

    private fun convertIfExpression(expr: KtIfExpression): JsonObject {
        incrementStat("KtIfExpression")
        return buildJsonObject {
            // Kotlin if is an expression, but we use xnkIfStmt
            // The transformation pass will handle if-expression vs if-statement
            put("kind", "xnkIfStmt")
            put("ifCondition", convertExpression(expr.condition))
            put("ifBody", convertExpressionOrBlock(expr.then))
            expr.`else`?.let {
                put("elseBody", convertExpressionOrBlock(it))
            }
        }
    }

    private fun convertExpressionOrBlock(expr: KtExpression?): JsonObject {
        if (expr == null) {
            return buildJsonObject {
                put("kind", "xnkBlockStmt")
                putJsonArray("blockBody") { }
            }
        }
        return when (expr) {
            is KtBlockExpression -> convertBlockExpression(expr)
            else -> buildJsonObject {
                put("kind", "xnkBlockStmt")
                putJsonArray("blockBody") {
                    add(convertExpression(expr))
                }
            }
        }
    }

    private fun convertWhenExpression(expr: KtWhenExpression): JsonObject {
        incrementStat("KtWhenExpression")
        // `when (val s = e) {...}`: `s` declared, then the when over it
        expr.subjectVariable?.let { v ->
            return buildJsonObject {
                put("kind", "xnkBlockStmt")
                putJsonArray("blockBody") {
                    add(convertProperty(v))
                    add(convertWhenOver(expr, buildJsonObject {
                        put("kind", "xnkIdentifier"); put("identName", v.name ?: "_subject")
                    }))
                }
            }
        }
        if (expr.subjectExpression == null) return whenAsIf(expr.entries, 0)
        return convertWhenOver(expr, convertExpression(expr.subjectExpression))
    }

    /** A `when` without a subject: an if / else-if chain, each entry's conditions or'ed. */
    private fun whenAsIf(entries: List<KtWhenEntry>, from: Int): JsonObject {
        val conds = entries.drop(from).filter { !it.isElse }
        val elseEntry = entries.firstOrNull { it.isElse }
        if (conds.isEmpty()) {
            return elseEntry?.let { convertExpressionOrBlock(it.expression) }
                ?: buildJsonObject { put("kind", "xnkBlockStmt"); putJsonArray("blockBody") {} }
        }
        fun condOf(e: KtWhenEntry): JsonObject =
            e.conditions.map { convertWhenCondition(it) }.reduce { a, b ->
                buildJsonObject {
                    put("kind", "xnkBinaryExpr"); put("binaryLeft", a)
                    put("binaryOp", "or"); put("binaryRight", b)
                }
            }
        return buildJsonObject {
            put("kind", "xnkIfStmt")
            put("ifCondition", condOf(conds[0]))
            put("ifBody", convertExpressionOrBlock(conds[0].expression))
            putJsonArray("elifBranches") {
                conds.drop(1).forEach { c ->
                    add(buildJsonObject {
                        put("condition", condOf(c))
                        put("body", convertExpressionOrBlock(c.expression))
                    })
                }
            }
            elseEntry?.let { put("elseBody", convertExpressionOrBlock(it.expression)) }
        }
    }

    private fun convertWhenOver(expr: KtWhenExpression, subject: JsonObject): JsonObject {
        return buildJsonObject {
            run {
                put("kind", "xnkSwitchStmt")
                put("switchExpr", subject)
                putJsonArray("switchCases") {
                    expr.entries.forEach { entry ->
                        add(convertWhenEntry(entry))
                    }
                }
            }
        }
    }

    private fun convertWhenEntry(entry: KtWhenEntry): JsonObject {
        incrementStat("KtWhenEntry")
        return buildJsonObject {
            if (entry.isElse) {
                put("kind", "xnkDefaultClause")
                put("defaultBody", convertExpressionOrBlock(entry.expression))
            } else {
                put("kind", "xnkCaseClause")
                putJsonArray("caseValues") {
                    entry.conditions.forEach { condition ->
                        add(convertWhenCondition(condition))
                    }
                }
                put("caseBody", convertExpressionOrBlock(entry.expression))
            }
        }
    }

    private fun convertWhenCondition(condition: KtWhenCondition): JsonObject {
        incrementStat("KtWhenCondition")
        return when (condition) {
            is KtWhenConditionWithExpression -> convertExpression(condition.expression)
            is KtWhenConditionInRange -> {
                buildJsonObject {
                    put("kind", "xnkBinaryExpr")
                    put("binaryLeft", buildJsonObject { put("kind", "xnkIdentifier"); put("identName", "_subject") })
                    put("binaryOp", if (condition.isNegated) "notin" else "in")
                    put("binaryRight", convertExpression(condition.rangeExpression))
                }
            }
            is KtWhenConditionIsPattern -> {
                buildJsonObject {
                    put("kind", "xnkBinaryExpr")
                    put("binaryLeft", buildJsonObject { put("kind", "xnkIdentifier"); put("identName", "_subject") })
                    put("binaryOp", if (condition.isNegated) "isnot" else "istype")
                    put("binaryRight", convertTypeReference(condition.typeReference!!))
                }
            }
            else -> buildJsonObject { put("kind", "xnkUnknown") }
        }
    }

    private fun convertWhileExpression(expr: KtWhileExpression): JsonObject {
        incrementStat("KtWhileExpression")
        return buildJsonObject {
            put("kind", "xnkWhileStmt")
            put("whileCondition", convertExpression(expr.condition))
            put("whileBody", convertExpressionOrBlock(expr.body))
        }
    }

    private fun convertDoWhileExpression(expr: KtDoWhileExpression): JsonObject {
        incrementStat("KtDoWhileExpression")
        return buildJsonObject {
            put("kind", "xnkExternal_DoWhile")
            put("extDoWhileBody", convertExpressionOrBlock(expr.body))
            put("extDoWhileCondition", convertExpression(expr.condition))
        }
    }

    private fun convertForExpression(expr: KtForExpression): JsonObject {
        incrementStat("KtForExpression")
        return buildJsonObject {
            put("kind", "xnkForeachStmt")

            // Loop variable
            val loopParam = expr.loopParameter
            if (loopParam != null) {
                put("foreachVar", buildJsonObject {
                    if (loopParam.destructuringDeclaration != null) {
                        // Destructuring: for ((a, b) in list)
                        put("kind", "xnkExternal_Destructure")
                        put("extDestructKind", "object")
                        putJsonArray("extDestructFields") {
                            loopParam.destructuringDeclaration!!.entries.forEach { entry ->
                                add(JsonPrimitive(entry.name ?: "_"))
                            }
                        }
                    } else {
                        put("kind", "xnkVarDecl")
                        put("declName", loopParam.name ?: "_")
                        loopParam.typeReference?.let {
                            put("declType", convertTypeReference(it))
                        }
                    }
                })
            }

            put("foreachIter", convertExpression(expr.loopRange))
            put("foreachBody", convertExpressionOrBlock(expr.body))
        }
    }

    private fun convertTryExpression(expr: KtTryExpression): JsonObject {
        incrementStat("KtTryExpression")
        return buildJsonObject {
            put("kind", "xnkTryStmt")
            put("tryBody", convertBlockExpression(expr.tryBlock))

            putJsonArray("catchClauses") {
                expr.catchClauses.forEach { clause ->
                    add(convertCatchClause(clause))
                }
            }

            expr.finallyBlock?.let { finally ->
                put("finallyClause", buildJsonObject {
                    put("kind", "xnkFinallyStmt")
                    put("finallyBody", convertBlockExpression(finally.finalExpression as? KtBlockExpression))
                })
            }
        }
    }

    private fun convertCatchClause(clause: KtCatchClause): JsonObject {
        incrementStat("KtCatchClause")
        return buildJsonObject {
            put("kind", "xnkCatchStmt")
            clause.catchParameter?.let { param ->
                put("catchVar", param.name)
                param.typeReference?.let {
                    put("catchType", convertTypeReference(it))
                }
            }
            put("catchBody", convertBlockExpression(clause.catchBody as? KtBlockExpression))
        }
    }

    private fun convertReturnExpression(expr: KtReturnExpression): JsonObject {
        incrementStat("KtReturnExpression")
        return buildJsonObject {
            put("kind", "xnkReturnStmt")
            expr.returnedExpression?.let {
                put("returnExpr", convertExpression(it))
            }
            expr.getLabelName()?.let {
                put("returnLabel", it)
            }
        }
    }

    private fun convertBreakExpression(expr: KtBreakExpression): JsonObject {
        incrementStat("KtBreakExpression")
        return buildJsonObject {
            put("kind", "xnkBreakStmt")
            expr.getLabelName()?.let {
                put("label", it)
            }
        }
    }

    private fun convertContinueExpression(expr: KtContinueExpression): JsonObject {
        incrementStat("KtContinueExpression")
        return buildJsonObject {
            put("kind", "xnkContinueStmt")
            expr.getLabelName()?.let {
                put("label", it)
            }
        }
    }

    private fun convertThrowExpression(expr: KtThrowExpression): JsonObject {
        incrementStat("KtThrowExpression")
        return buildJsonObject {
            put("kind", "xnkThrowStmt")
            put("throwExpr", convertExpression(expr.thrownExpression))
        }
    }

    private fun convertCallExpression(expr: KtCallExpression): JsonObject {
        incrementStat("KtCallExpression")
        val rc = bindings?.let { expr.getResolvedCall(it) }
        val target = rc?.resultingDescriptor?.containingDeclaration?.fqNameSafe?.asString()
        val calleeName = expr.calleeExpression?.text
        if ((calleeName == "Pair" || calleeName == "Triple") &&
            (target == null || target == "kotlin.Pair" || target == "kotlin.Triple")) {
            // `Pair(a, b)`: a tuple
            return buildJsonObject {
                put("kind", "xnkTupleExpr")
                putJsonArray("elements") {
                    expr.valueArguments.forEach { a -> add(convertExpression(a.getArgumentExpression())) }
                }
            }
        }
        return buildJsonObject {
            put("kind", "xnkCallExpr")
            put("callee", convertExpression(expr.calleeExpression))
            put("args", callArgs(expr))

            // Lambda arguments (trailing lambda)
            expr.lambdaArguments.forEach { lambda ->
                // Already included via valueArguments
            }

            // Type arguments
            expr.typeArguments.let { typeArgs ->
                if (typeArgs.isNotEmpty()) {
                    putJsonArray("typeArguments") {
                        typeArgs.forEach { arg ->
                            add(convertTypeProjection(arg))
                        }
                    }
                }
            }
        }
    }

    /**
     * A call's arguments. For a callee with a `vararg` parameter, every
     * argument is named by its parameter and the vararg's are one list
     * (`*xs` passes the list itself), so the callee takes a list.
     */
    private fun callArgs(expr: KtCallExpression): JsonArray {
        val rc = bindings?.let { expr.getResolvedCall(it) }
        // only a fn of this file: a library's (`listOf`) keeps its arguments as written
        val own = rc?.let {
            DescriptorToSourceUtils.descriptorToDeclaration(it.resultingDescriptor)?.containingFile ==
                expr.containingFile
        } == true
        val variadic = own &&
            rc!!.resultingDescriptor.valueParameters.any { it.varargElementType != null }
        return buildJsonArray {
            if (variadic) {
                rc!!.resultingDescriptor.valueParameters.forEach { p ->
                    val ra = rc.valueArguments[p] ?: return@forEach
                    if (ra is DefaultValueArgument) return@forEach
                    val value = if (p.varargElementType != null) {
                        val spread = ra.arguments.singleOrNull()?.takeIf { it.getSpreadElement() != null }
                        if (spread != null) convertExpression(spread.getArgumentExpression())
                        else buildJsonObject {
                            put("kind", "xnkSequenceLiteral")
                            putJsonArray("elements") {
                                ra.arguments.forEach { a -> add(convertExpression(a.getArgumentExpression())) }
                            }
                            xlangType(p.type)?.let { put("collectionType", it) }
                        }
                    } else convertExpression(ra.arguments.single().getArgumentExpression())
                    add(buildJsonObject {
                        put("kind", "xnkArgument")
                        put("argName", p.name.asString())
                        put("argValue", value)
                    })
                }
            } else {
                expr.valueArguments.forEach { arg -> add(convertValueArgument(arg)) }
            }
        }
    }

    private fun convertValueArgument(arg: ValueArgument): JsonObject {
        incrementStat("KtValueArgument")
        return buildJsonObject {
            put("kind", "xnkArgument")
            arg.getArgumentName()?.let {
                put("argName", it.asName.asString())
            }

            val argExpr = arg.getArgumentExpression()
            if (arg.getSpreadElement() != null) {
                put("argValue", buildJsonObject {
                    put("kind", "xnkUnaryExpr")
                    put("unaryOp", "spread")
                    put("unaryOperand", convertExpression(argExpr))
                })
            } else {
                put("argValue", convertExpression(argExpr))
            }
        }
    }

    private fun convertDotQualifiedExpression(expr: KtDotQualifiedExpression): JsonObject {
        incrementStat("KtDotQualifiedExpression")

        val selector = expr.selectorExpression

        return when (selector) {
            is KtCallExpression -> {
                buildJsonObject {
                    put("kind", "xnkCallExpr")
                    put("callee", buildJsonObject {
                        put("kind", "xnkMemberAccessExpr")
                        put("memberExpr", convertExpression(expr.receiverExpression))
                        put("memberName", selector.calleeExpression?.text ?: "")
                    })
                    put("args", callArgs(selector))
                    selector.typeArguments.let { typeArgs ->
                        if (typeArgs.isNotEmpty()) {
                            putJsonArray("typeArguments") {
                                typeArgs.forEach { arg ->
                                    add(convertTypeProjection(arg))
                                }
                            }
                        }
                    }
                }
            }
            else -> {
                buildJsonObject {
                    put("kind", "xnkMemberAccessExpr")
                    put("memberExpr", convertExpression(expr.receiverExpression))
                    put("memberName", selector?.text ?: "")
                }
            }
        }
    }

    private fun convertSafeQualifiedExpression(expr: KtSafeQualifiedExpression): JsonObject {
        incrementStat("KtSafeQualifiedExpression")

        val selector = expr.selectorExpression

        return buildJsonObject {
            put("kind", "xnkExternal_SafeNavigation")
            put("extSafeNavObject", convertExpression(expr.receiverExpression))
            put("extSafeNavMember", selector?.text ?: "")

            // If selector is a call, include the call info
            if (selector is KtCallExpression) {
                put("isCall", true)
                putJsonArray("args") {
                    selector.valueArguments.forEach { arg ->
                        add(convertValueArgument(arg))
                    }
                }
            }
        }
    }

    private fun convertArrayAccessExpression(expr: KtArrayAccessExpression): JsonObject {
        incrementStat("KtArrayAccessExpression")
        return buildJsonObject {
            put("kind", "xnkIndexExpr")
            put("indexExpr", convertExpression(expr.arrayExpression))
            putJsonArray("indexArgs") {
                expr.indexExpressions.forEach { idx ->
                    add(convertExpression(idx))
                }
            }
        }
    }

    private fun convertLambdaExpression(expr: KtLambdaExpression): JsonObject {
        incrementStat("KtLambdaExpression")
        return buildJsonObject {
            put("kind", "xnkLambdaExpr")

            putJsonArray("lambdaParams") {
                expr.valueParameters.forEach { param ->
                    add(convertParameter(param))
                }
                if (expr.valueParameters.isEmpty()) {
                    // the implicit `it`, typed as the compiler typed it
                    val fd = bindings?.get(BindingContext.FUNCTION, expr.functionLiteral)
                    val itParam = fd?.valueParameters?.singleOrNull()
                    if (itParam != null) {
                        add(buildJsonObject {
                            put("kind", "xnkParameter")
                            put("paramName", "it")
                            xlangType(itParam.type)?.let { put("paramType", it) }
                        })
                    }
                }
            }

            put("lambdaBody", convertBlockExpression(expr.bodyExpression))
        }
    }

    private fun convertAnonymousInitializer(expr: KtAnonymousInitializer): JsonObject {
        incrementStat("KtAnonymousInitializer")
        return buildJsonObject {
            put("kind", "xnkBlockStmt")
            put("isInitializer", true)
            (expr.body as? KtBlockExpression)?.let { block ->
                putJsonArray("blockBody") {
                    block.statements.forEach { stmt ->
                        add(convertExpression(stmt))
                    }
                }
            }
        }
    }

    private fun convertObjectLiteral(expr: KtObjectLiteralExpression): JsonObject {
        incrementStat("KtObjectLiteralExpression")
        return buildJsonObject {
            put("kind", "xnkCallExpr")
            put("isNewExpr", true)
            put("isAnonymous", true)

            val objDecl = expr.objectDeclaration

            // Base types
            objDecl.superTypeListEntries.firstOrNull()?.let { entry ->
                put("callType", convertSuperTypeEntry(entry))
            }

            // Constructor arguments
            val superCall = objDecl.superTypeListEntries.filterIsInstance<KtSuperTypeCallEntry>().firstOrNull()
            putJsonArray("callArgs") {
                superCall?.valueArguments?.forEach { arg ->
                    add(convertValueArgument(arg))
                }
            }

            // Anonymous class body
            objDecl.body?.let { body ->
                putJsonArray("anonymousClassBody") {
                    body.declarations.forEach { decl ->
                        add(convertDeclaration(decl))
                    }
                }
            }
        }
    }

    private fun convertCallableReference(expr: KtCallableReferenceExpression): JsonObject {
        incrementStat("KtCallableReferenceExpression")
        return buildJsonObject {
            put("kind", "xnkMethodReference")
            expr.receiverExpression?.let {
                put("refObject", convertExpression(it))
            }
            put("refMethod", expr.callableReference.getReferencedName())
        }
    }

    private fun convertCollectionLiteral(expr: KtCollectionLiteralExpression): JsonObject {
        incrementStat("KtCollectionLiteralExpression")
        return buildJsonObject {
            put("kind", "xnkArrayLiteral")
            putJsonArray("elements") {
                expr.getInnerExpressions().forEach { elem ->
                    add(convertExpression(elem))
                }
            }
        }
    }

    private fun convertLabeledExpression(expr: KtLabeledExpression): JsonObject {
        incrementStat("KtLabeledExpression")
        return buildJsonObject {
            put("kind", "xnkLabeledStmt")
            put("labelName", expr.getLabelName() ?: "")
            put("labeledStmt", convertExpression(expr.baseExpression))
        }
    }

    private fun convertAnnotatedExpression(expr: KtAnnotatedExpression): JsonObject {
        incrementStat("KtAnnotatedExpression")
        val baseExpr = convertExpression(expr.baseExpression)

        // Add annotations to the base expression
        return buildJsonObject {
            baseExpr.forEach { (key, value) -> put(key, value) }
            putJsonArray("decorators") {
                expr.annotationEntries.forEach { ann ->
                    add(convertAnnotation(ann))
                }
            }
        }
    }

    private fun convertClassLiteral(expr: KtClassLiteralExpression): JsonObject {
        incrementStat("KtClassLiteralExpression")
        return buildJsonObject {
            put("kind", "xnkTypeOfExpr")
            expr.receiverExpression?.let {
                put("typeOfType", convertExpression(it))
            }
        }
    }

    private fun convertDoubleColonExpression(expr: KtDoubleColonExpression): JsonObject {
        incrementStat("KtDoubleColonExpression")
        return when (expr) {
            is KtCallableReferenceExpression -> convertCallableReference(expr)
            is KtClassLiteralExpression -> convertClassLiteral(expr)
            else -> buildJsonObject {
                put("kind", "xnkMethodReference")
                expr.receiverExpression?.let {
                    put("refObject", convertExpression(it))
                }
            }
        }
    }

    // ============================================================================
    // TYPE CONVERSION
    // ============================================================================

    private fun convertTypeReference(typeRef: KtTypeReference): JsonObject {
        incrementStat("KtTypeReference")
        val typeElement = typeRef.typeElement
        return convertTypeElement(typeElement)
    }

    private fun convertTypeElement(typeElement: KtTypeElement?): JsonObject {
        if (typeElement == null) {
            return buildJsonObject {
                put("kind", "xnkNamedType")
                put("typeName", "Any")
            }
        }

        return when (typeElement) {
            is KtUserType -> convertUserType(typeElement)
            is KtNullableType -> convertNullableType(typeElement)
            is KtFunctionType -> convertFunctionType(typeElement)
            is KtDynamicType -> {
                incrementStat("KtDynamicType")
                buildJsonObject {
                    put("kind", "xnkDynamicType")
                }
            }
            is KtSelfType -> {
                incrementStat("KtSelfType")
                buildJsonObject {
                    put("kind", "xnkNamedType")
                    put("typeName", "Self")
                    put("isSelfType", true)
                }
            }
            is KtIntersectionType -> {
                incrementStat("KtIntersectionType")
                buildJsonObject {
                    put("kind", "xnkIntersectionType")
                    putJsonArray("typeMembers") {
                        typeElement.getLeftTypeRef()?.let { add(convertTypeReference(it)) }
                        typeElement.getRightTypeRef()?.let { add(convertTypeReference(it)) }
                    }
                }
            }
            else -> {
                incrementStat("UnknownTypeElement_${typeElement::class.simpleName}")
                buildJsonObject {
                    put("kind", "xnkNamedType")
                    put("typeName", typeElement.text)
                }
            }
        }
    }

    private fun listOfType(t: JsonObject): JsonObject = buildJsonObject {
        put("kind", "xnkGenericType")
        put("genericTypeName", "List")
        putJsonArray("genericArgs") { add(t) }
    }

    private fun namedType(n: String): JsonObject = buildJsonObject {
        put("kind", "xnkNamedType"); put("typeName", n)
    }

    private val primitiveArrays = mapOf(
        "CharArray" to "Char", "IntArray" to "Int", "LongArray" to "Long",
        "ShortArray" to "Short", "ByteArray" to "Byte", "DoubleArray" to "Double",
        "FloatArray" to "Float", "BooleanArray" to "Boolean")

    private fun convertUserType(type: KtUserType): JsonObject {
        incrementStat("KtUserType")

        val typeArgs = type.typeArguments
        val name = type.referencedName ?: ""
        if (type.qualifier == null) {
            // `Pair<A, B>` and `Triple<A, B, C>` are tuples; `CharArray` a list of Char
            if ((name == "Pair" && typeArgs.size == 2) || (name == "Triple" && typeArgs.size == 3)) {
                return buildJsonObject {
                    put("kind", "xnkTupleType")
                    putJsonArray("tupleTypeElements") { typeArgs.forEach { add(convertTypeProjection(it)) } }
                }
            }
            primitiveArrays[name]?.let { return listOfType(namedType(it)) }
            // an iterator is the list of what it has yet to give (ktMethod)
            if (name in listOf("Iterator", "MutableIterator", "ListIterator") && typeArgs.size == 1) {
                return buildJsonObject {
                    put("kind", "xnkGenericType")
                    put("genericTypeName", "List")
                    putJsonArray("genericArgs") { add(convertTypeProjection(typeArgs[0])) }
                }
            }
        }

        return buildJsonObject {
            if (typeArgs.isNotEmpty()) {
                put("kind", "xnkGenericType")
                put("genericTypeName", type.referencedName ?: "")
                putJsonArray("genericArgs") {
                    typeArgs.forEach { arg ->
                        add(convertTypeProjection(arg))
                    }
                }
            } else {
                put("kind", "xnkNamedType")
                put("typeName", type.text)
            }

            // Handle qualified types (e.g., com.example.MyClass)
            type.qualifier?.let { qualifier ->
                put("qualifier", convertUserType(qualifier))
            }
        }
    }

    private fun convertNullableType(type: KtNullableType): JsonObject {
        incrementStat("KtNullableType")
        val innerType = convertTypeElement(type.innerType)
        return buildJsonObject {
            innerType.forEach { (key, value) -> put(key, value) }
            put("isNullable", true)
        }
    }

    private fun convertFunctionType(type: KtFunctionType): JsonObject {
        incrementStat("KtFunctionType")
        return buildJsonObject {
            put("kind", "xnkFuncType")

            // Receiver type (for extension function types)
            type.receiverTypeReference?.let {
                put("receiverType", convertTypeReference(it))
            }

            putJsonArray("funcParams") {
                type.parameters.forEach { param ->
                    add(buildJsonObject {
                        put("kind", "xnkParameter")
                        param.name?.let { put("paramName", it) }
                        param.typeReference?.let {
                            put("paramType", convertTypeReference(it))
                        }
                    })
                }
            }

            type.returnTypeReference?.let {
                put("funcReturnType", convertTypeReference(it))
            }

            if ((type.parent as? KtTypeReference)?.hasModifier(KtTokens.SUSPEND_KEYWORD) == true) {
                put("isSuspend", true)
            }
        }
    }

    private fun convertTypeProjection(projection: KtTypeProjection): JsonObject {
        incrementStat("KtTypeProjection")

        val variance = projection.projectionKind

        if (variance == KtProjectionKind.STAR) {
            return buildJsonObject {
                put("kind", "xnkNamedType")
                put("typeName", "*")
                put("importKind", "ikNamespace")
            }
        }

        val typeRef = projection.typeReference
        val baseType = if (typeRef != null) convertTypeReference(typeRef) else buildJsonObject {
            put("kind", "xnkNamedType")
            put("typeName", "Any")
        }

        return buildJsonObject {
            baseType.forEach { (key, value) -> put(key, value) }
            when (variance) {
                KtProjectionKind.IN -> put("variance", "in")
                KtProjectionKind.OUT -> put("variance", "out")
                else -> {}
            }
        }
    }

    private fun convertTypeParameter(param: KtTypeParameter): JsonObject {
        incrementStat("KtTypeParameter")
        return buildJsonObject {
            put("kind", "xnkGenericParameter")
            put("genericParamName", param.name ?: "")

            // Variance
            when {
                param.hasModifier(KtTokens.IN_KEYWORD) -> put("variance", "in")
                param.hasModifier(KtTokens.OUT_KEYWORD) -> put("variance", "out")
            }

            // Bounds (constraints)
            val bounds = mutableListOf<JsonObject>()
            param.extendsBound?.let { bound ->
                bounds.add(convertTypeReference(bound))
            }
            if (bounds.isNotEmpty()) {
                putJsonArray("bounds") {
                    bounds.forEach { add(it) }
                }
            }

            // Reified
            if (param.hasModifier(KtTokens.REIFIED_KEYWORD)) {
                put("isReified", true)
            }
        }
    }

    private fun convertSuperTypeEntry(entry: KtSuperTypeListEntry): JsonObject {
        incrementStat("KtSuperTypeListEntry")
        return when (entry) {
            is KtSuperTypeCallEntry -> {
                // Constructor call: Class(args)
                buildJsonObject {
                    entry.typeReference?.let { typeRef ->
                        val typeNode = convertTypeReference(typeRef)
                        typeNode.forEach { (key, value) -> put(key, value) }
                    }
                    put("hasConstructorCall", true)
                    putJsonArray("constructorArgs") {
                        entry.valueArguments.forEach { arg ->
                            add(convertValueArgument(arg))
                        }
                    }
                }
            }
            is KtSuperTypeEntry -> {
                entry.typeReference?.let { convertTypeReference(it) } ?: buildJsonObject {
                    put("kind", "xnkNamedType")
                    put("typeName", "Any")
                }
            }
            is KtDelegatedSuperTypeEntry -> {
                buildJsonObject {
                    entry.typeReference?.let { typeRef ->
                        val typeNode = convertTypeReference(typeRef)
                        typeNode.forEach { (key, value) -> put(key, value) }
                    }
                    put("isDelegated", true)
                    entry.delegateExpression?.let {
                        put("delegateExpr", convertExpression(it))
                    }
                }
            }
            else -> buildJsonObject {
                put("kind", "xnkNamedType")
                put("typeName", entry.text)
            }
        }
    }

    // ============================================================================
    // HELPER METHODS
    // ============================================================================

    private fun convertParameter(param: KtParameter, isConstructorParam: Boolean = false): JsonObject {
        incrementStat("KtParameter")
        return buildJsonObject {
            put("kind", "xnkParameter")
            put("paramName", param.name ?: "")

            (param.typeReference?.let { convertTypeReference(it) }
                ?: if (param.parent?.parent is KtFunctionLiteral) inferredType(param) else null)
                ?.let { t ->
                    // `vararg xs: T` is a list of T inside the function
                    put("paramType", if (param.isVarArg) listOfType(t) else t)
                }

            param.defaultValue?.let {
                put("defaultValue", convertExpression(it))
            }

            // Constructor parameter properties (val/var in constructor)
            if (isConstructorParam) {
                when {
                    param.hasValOrVar() -> {
                        put("isProperty", true)
                        put("isMutable", param.isMutable)
                    }
                }
            }

            // Annotations
            val annotations = param.annotationEntries
            if (annotations.isNotEmpty()) {
                putJsonArray("decorators") {
                    annotations.forEach { add(convertAnnotation(it)) }
                }
            }

            // Crossinline, noinline modifiers
            if (param.hasModifier(KtTokens.CROSSINLINE_KEYWORD)) put("isCrossinline", true)
            if (param.hasModifier(KtTokens.NOINLINE_KEYWORD)) put("isNoinline", true)
        }
    }

    private fun convertAnnotation(annotation: KtAnnotationEntry): JsonObject {
        incrementStat("KtAnnotationEntry")
        return buildJsonObject {
            put("kind", "xnkDecorator")
            put("decoratorExpr", buildJsonObject {
                put("kind", "xnkCallExpr")
                put("callee", buildJsonObject {
                    put("kind", "xnkIdentifier")
                    put("identName", annotation.shortName?.asString() ?: "")
                })
                putJsonArray("args") {
                    annotation.valueArguments.forEach { arg ->
                        add(convertValueArgument(arg))
                    }
                }
            })

            // Annotation use-site target (field, get, set, param, etc.)
            annotation.useSiteTarget?.let { target ->
                put("useSiteTarget", target.text)
            }
        }
    }

    private fun convertModifiers(element: KtModifierListOwner): JsonObject {
        incrementStat("Modifiers")
        return buildJsonObject {
            put("isPublic", element.hasModifier(KtTokens.PUBLIC_KEYWORD) ||
                (!element.hasModifier(KtTokens.PRIVATE_KEYWORD) &&
                 !element.hasModifier(KtTokens.PROTECTED_KEYWORD) &&
                 !element.hasModifier(KtTokens.INTERNAL_KEYWORD)))
            put("isPrivate", element.hasModifier(KtTokens.PRIVATE_KEYWORD))
            put("isProtected", element.hasModifier(KtTokens.PROTECTED_KEYWORD))
            put("isInternal", element.hasModifier(KtTokens.INTERNAL_KEYWORD))
            put("isFinal", !element.hasModifier(KtTokens.OPEN_KEYWORD) &&
                          !element.hasModifier(KtTokens.ABSTRACT_KEYWORD) &&
                          !element.hasModifier(KtTokens.OVERRIDE_KEYWORD))
            put("isAbstract", element.hasModifier(KtTokens.ABSTRACT_KEYWORD))
            put("isOpen", element.hasModifier(KtTokens.OPEN_KEYWORD))
            put("isOverride", element.hasModifier(KtTokens.OVERRIDE_KEYWORD))
            put("isConst", element.hasModifier(KtTokens.CONST_KEYWORD))
            put("isExpect", element.hasModifier(KtTokens.EXPECT_KEYWORD))
            put("isActual", element.hasModifier(KtTokens.ACTUAL_KEYWORD))
        }
    }

    private fun getVisibility(element: KtModifierListOwner): String {
        return when {
            element.hasModifier(KtTokens.PRIVATE_KEYWORD) -> "private"
            element.hasModifier(KtTokens.PROTECTED_KEYWORD) -> "protected"
            element.hasModifier(KtTokens.INTERNAL_KEYWORD) -> "internal"
            else -> "public"
        }
    }
}

// Kotlin node types (for reference)
object KtNodeTypes {
    val INTEGER_CONSTANT = org.jetbrains.kotlin.lexer.KtTokens.INTEGER_LITERAL
    val FLOAT_CONSTANT = org.jetbrains.kotlin.lexer.KtTokens.FLOAT_LITERAL
    val CHARACTER_CONSTANT = org.jetbrains.kotlin.lexer.KtTokens.CHARACTER_LITERAL
    val BOOLEAN_CONSTANT = org.jetbrains.kotlin.lexer.KtTokens.IDENTIFIER // true/false are identifiers
    val NULL = org.jetbrains.kotlin.lexer.KtTokens.NULL_KEYWORD
}
