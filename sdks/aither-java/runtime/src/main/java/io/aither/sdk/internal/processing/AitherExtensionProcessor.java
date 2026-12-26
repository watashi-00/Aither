package io.aither.sdk.internal.processing;

import io.aither.sdk.runtime.AitherExtensions;
import io.aither.sdk.runtime.ExtensionCodegen;
import io.aither.sdk.runtime.ExtensionDeclaration;
import java.io.IOException;
import java.io.Writer;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import javax.annotation.processing.AbstractProcessor;
import javax.annotation.processing.RoundEnvironment;
import javax.annotation.processing.SupportedAnnotationTypes;
import javax.annotation.processing.SupportedOptions;
import javax.lang.model.SourceVersion;
import javax.lang.model.element.Element;
import javax.lang.model.element.PackageElement;
import javax.lang.model.element.TypeElement;
import javax.lang.model.element.VariableElement;
import javax.tools.Diagnostic;
import javax.tools.FileObject;
import javax.tools.JavaFileObject;
import javax.tools.StandardLocation;

/**
 * Generates typed extension interfaces during compilation, in the
 * Lombok model: the consumer annotates one type with
 * {@link AitherExtensions}, and this standard processor generates a
 * new source file with the interface and its records in the same
 * {@code javac} invocation. No AST rewriting, no internal javac API,
 * no separate generation step and no build plugin.
 *
 * <p>The declaration is read as a literal table, never executed, so
 * the processor is safe to run in an IDE. An IDE without annotation
 * processing enabled for the project may mark the generated type
 * unresolved until a build or a project synchronization runs this
 * processor; the build itself resolves it in one normal compile.
 */
@SupportedAnnotationTypes("io.aither.sdk.runtime.AitherExtensions")
@SupportedOptions("aither.extensions.dir")
public final class AitherExtensionProcessor extends AbstractProcessor {

    /**
     * Extension compatibility level this Runtime provides, mirroring
     * the loader in {@code src/aither/core/extensions/init.lua}. A
     * manifest the loader would reject must fail here, at compile
     * time, instead of generating an interface for an extension
     * that can never load.
     */
    private static final int COMPATIBILITY_VERSION = 1;

    /** Generated qualified type name to the extension that claimed it. */
    private final Map<String, String> generated = new LinkedHashMap<>();

    @Override
    public SourceVersion getSupportedSourceVersion() {
        return SourceVersion.latestSupported();
    }

    @Override
    public boolean process(
        Set<? extends TypeElement> annotations,
        RoundEnvironment round
    ) {
        for (Element element
            : round.getElementsAnnotatedWith(AitherExtensions.class)) {
            AitherExtensions annotation =
                element.getAnnotation(AitherExtensions.class);
            String packageName = packageOf(element);
            for (String value : annotation.value()) {
                generate(element, packageName, value);
            }
        }
        return true;
    }

    private void generate(Element element, String packageName, String value) {
        try {
            Path manifest = resolveManifest(value);
            Map<String, Object> manifestTable = LuaLiteral.parseTable(
                Files.readString(manifest, StandardCharsets.UTF_8),
                manifest.toString());
            ValidatedManifest validated =
                validateManifest(manifestTable, manifest);
            String name = validated.name();
            String version = validated.version();
            int compatibility = validated.compatibility();
            String functionsModule = validated.functionsModule();
            if (functionsModule == null) {
                throw new IllegalArgumentException(
                    manifest + ": extension " + name
                        + " declares no typed functions; there is no"
                        + " interface to generate");
            }
            Path declarationFile = manifest.getParent()
                .resolve(functionsModule.replace('.', '/') + ".lua");
            Map<String, Object> functions = LuaLiteral.parseTable(
                Files.readString(declarationFile, StandardCharsets.UTF_8),
                declarationFile.toString());
            Map<String, Object> metadata = new LinkedHashMap<>();
            metadata.put("name", name);
            metadata.put("functions", functions);
            ExtensionDeclaration declaration =
                ExtensionDeclaration.fromLoadMetadata(metadata);
            if (declaration == null) {
                throw new IllegalArgumentException(
                    declarationFile + ": extension " + name
                        + " declares no typed functions");
            }
            String interfaceName = interfaceName(name);
            String qualified = packageName.isEmpty()
                ? interfaceName
                : packageName + "." + interfaceName;
            String claimedBy = generated.putIfAbsent(qualified, name);
            if (claimedBy != null) {
                if (claimedBy.equals(name)) {
                    // The same extension declared twice generates once.
                    return;
                }
                throw new IllegalArgumentException(
                    "generated interface " + qualified + " for extension "
                        + name + " collides with the interface already"
                        + " generated for extension " + claimedBy
                        + "; annotate the two extensions from types in"
                        + " different packages so each generated interface"
                        + " lands in its own package");
            }
            TypeElement existing = processingEnv.getElementUtils()
                .getTypeElement(qualified);
            if (existing != null) {
                if (name.equals(embeddedExtensionName(existing))) {
                    // The interface generated by a previous build is
                    // already a compile input; generating it again
                    // would only recreate the same type.
                    return;
                }
                generated.remove(qualified);
                throw new IllegalArgumentException(
                    "generated interface " + qualified + " for extension "
                        + name + " collides with the existing type "
                        + qualified + "; rename the existing type or"
                        + " annotate the extension from a type in another"
                        + " package");
            }
            String source = ExtensionCodegen.javaSource(
                name, version, compatibility, declaration,
                packageName.isEmpty() ? "generated" : packageName,
                interfaceName, embeddedManifestPath(value));
            if (packageName.isEmpty()) {
                // The generated type lives beside the annotated code,
                // which may be in the default package.
                source = source.replaceFirst(
                    "package generated;\n\n", "");
            }
            JavaFileObject file;
            try {
                file = processingEnv.getFiler()
                    .createSourceFile(qualified, element);
            } catch (IOException collision) {
                throw new IllegalArgumentException(
                    "generated interface " + qualified + " for extension "
                        + name + " could not be created because that type"
                        + " already exists in this compilation; rename the"
                        + " existing type or annotate the extension from a"
                        + " type in another package ("
                        + collision.getMessage() + ")",
                    collision);
            }
            try (Writer writer = file.openWriter()) {
                writer.write(source);
            }
        } catch (IOException | RuntimeException failure) {
            processingEnv.getMessager().printMessage(
                Diagnostic.Kind.ERROR,
                "Aither extension generation failed for \"" + value
                    + "\": " + failure.getMessage(),
                element);
        }
    }

    /**
     * The path embedded in the generated interface: one declaration
     * in the annotation is the whole flow, so loadExtension(Class)
     * loads by the same convention. A plain name embeds the
     * conventional installed path; an explicit directory or manifest
     * path embeds itself. A compile-time extensions directory only
     * changes where the processor reads, not where the application
     * loads from; a different runtime location uses the explicit
     * loadExtension(String, Class) form, equally valid.
     */
    private static String embeddedManifestPath(String value) {
        String normalized = value.replace('\\', '/');
        if (!normalized.contains("/")) {
            return "extensions/" + normalized + "/manifest.lua";
        }
        return normalized.endsWith("manifest.lua")
            ? normalized
            : normalized + "/manifest.lua";
    }

    private Path resolveManifest(String value) {
        Path direct = Path.of(value);
        if (Files.isRegularFile(direct)) {
            return direct;
        }
        Path directoryManifest = direct.resolve("manifest.lua");
        if (Files.isRegularFile(directoryManifest)) {
            return directoryManifest;
        }
        String extensionsDir = processingEnv.getOptions()
            .get("aither.extensions.dir");
        if (extensionsDir != null) {
            Path configured = Path.of(extensionsDir, value, "manifest.lua");
            if (Files.isRegularFile(configured)) {
                return configured;
            }
        }
        // Installed extensions live at the project root, which may be
        // an ancestor of the module being compiled. The compiler
        // working directory is not that root under Gradle, whose
        // compile worker runs outside the project directory, so the
        // build output locations anchor the search as well: generated
        // sources and classes land under the project in both Gradle
        // (build/...) and Maven (target/...).
        Path installed = Path.of("extensions", value, "manifest.lua");
        for (Path root : searchRoots()) {
            Path ancestor = root;
            while (ancestor != null) {
                Path candidate = ancestor.resolve(installed);
                if (Files.isRegularFile(candidate)) {
                    return candidate;
                }
                Path relative = ancestor.resolve(directoryManifest);
                if (Files.isRegularFile(relative)) {
                    return relative;
                }
                ancestor = ancestor.getParent();
            }
        }
        throw new IllegalArgumentException(
            "extension \"" + value + "\" not found: looked for "
                + direct + ", " + directoryManifest + " and " + installed
                + " under the build output and working directories"
                + "; install the extension or pass its manifest path");
    }

    private List<Path> searchRoots() {
        List<Path> roots = new ArrayList<>();
        for (StandardLocation location : List.of(
            StandardLocation.SOURCE_OUTPUT,
            StandardLocation.CLASS_OUTPUT
        )) {
            try {
                FileObject probe = processingEnv.getFiler()
                    .getResource(location, "", "aither-extension-probe");
                URI uri = probe.toUri();
                if ("file".equals(uri.getScheme())) {
                    Path parent = Path.of(uri).getParent();
                    if (parent != null) {
                        roots.add(parent);
                    }
                }
            } catch (IOException | RuntimeException unavailable) {
                // A location the build tool does not expose simply
                // contributes no root; the working directory below
                // still covers a manual javac invocation.
            }
        }
        roots.add(Path.of("").toAbsolutePath());
        return roots;
    }

    private record ValidatedManifest(
        String name,
        String version,
        int compatibility,
        String functionsModule
    ) {
    }

    /**
     * The loader's manifest contract, checked at compile time:
     * every manifest {@code validate_manifest} in the Lua loader
     * rejects is rejected here with the same reason, so a generated
     * interface never describes an extension that cannot load.
     */
    private static ValidatedManifest validateManifest(
        Map<String, Object> table,
        Path manifest
    ) {
        if (!(table.get("name") instanceof String name)
                || !name.matches("[A-Za-z][A-Za-z0-9._-]*")) {
            throw failure(manifest,
                "Extension manifest name must be a valid extension"
                    + " identifier");
        }
        if (table.containsKey("aither_api")) {
            throw failure(manifest,
                "Extension manifest field aither_api is no longer"
                    + " supported; declare aither_version and"
                    + " compatibility instead");
        }
        if (!(table.get("version") instanceof String version)
                || version.isEmpty()) {
            throw failure(manifest,
                "Extension manifest requires a version");
        }
        if (!(table.get("aither_version") instanceof String aitherVersion)
                || aitherVersion.isEmpty()) {
            throw failure(manifest,
                "Extension manifest requires aither_version, the Aither"
                    + " version the extension targets");
        }
        if (!(table.get("compatibility") instanceof Number number)
                || !Double.isFinite(number.doubleValue())
                || number.doubleValue() != Math.rint(number.doubleValue())
                || number.doubleValue() < 0) {
            throw failure(manifest,
                "Extension manifest compatibility must be a"
                    + " non-negative integer");
        }
        if (number.doubleValue() > COMPATIBILITY_VERSION) {
            throw failure(manifest,
                "Extension " + name + " requires Aither compatibility "
                    + formatLevel(number.doubleValue())
                    + ", but this Runtime provides compatibility "
                    + COMPATIBILITY_VERSION
                    + "; update Aither to load this extension");
        }
        int compatibility = number.intValue();
        Object requires = table.get("requires");
        if (requires != null) {
            validateStringArray(requires,
                "Extension manifest requires", manifest, false);
        }
        Object provides = table.get("provides");
        if (provides != null) {
            validateProvides(provides, manifest);
        }
        String functionsModule = null;
        Object functions = table.get("functions");
        if (functions != null) {
            if (!(functions instanceof String module)
                    || !isDottedModule(module)) {
                throw failure(manifest,
                    "Extension manifest functions must be a dotted Lua"
                        + " module name");
            }
            functionsModule = module;
        }
        if (!(table.get("entrypoint") instanceof String entrypoint)
                || entrypoint.isEmpty()) {
            throw failure(manifest,
                "Extension manifest requires a non-empty entrypoint");
        }
        if (!isDottedModule(entrypoint)) {
            throw failure(manifest,
                "Extension entrypoint must be a dotted Lua module name");
        }
        return new ValidatedManifest(
            name, version, compatibility, functionsModule);
    }

    private static void validateProvides(Object provides, Path manifest) {
        if (!(provides instanceof Map<?, ?> capabilities)) {
            throw failure(manifest,
                "Extension manifest provides must be a table");
        }
        for (Map.Entry<?, ?> entry : capabilities.entrySet()) {
            if (!(entry.getKey() instanceof String capability)
                    || !capability.matches("[A-Za-z][A-Za-z0-9_]*")) {
                throw failure(manifest,
                    "Extension manifest capability names must be valid"
                        + " identifiers");
            }
            validateStringArray(entry.getValue(),
                "Extension manifest capability " + capability,
                manifest, true);
        }
    }

    /**
     * A dense Lua array of non-empty strings. The literal parser
     * keys positional entries "1", "2", ...; any other key, a gap,
     * or a non-string entry is what the loader rejects. With
     * {@code capabilityNames}, entries must also be valid extension
     * identifiers without duplicates, as the loader requires of
     * provided capability names.
     */
    private static void validateStringArray(
        Object value,
        String description,
        Path manifest,
        boolean capabilityNames
    ) {
        if (!(value instanceof Map<?, ?> array)) {
            throw failure(manifest,
                description + " must be an array of non-empty strings");
        }
        List<String> seen = new ArrayList<>();
        for (int index = 1; index <= array.size(); index++) {
            Object item = array.get(String.valueOf(index));
            if (!(item instanceof String text) || text.isEmpty()) {
                throw failure(manifest,
                    description
                        + " must be a dense array of non-empty strings");
            }
            if (capabilityNames) {
                if (!text.matches("[A-Za-z][A-Za-z0-9._-]*")) {
                    throw failure(manifest,
                        "Extension capability names must be valid"
                            + " identifiers");
                }
                if (seen.contains(text)) {
                    throw failure(manifest,
                        "Extension capability names must not contain"
                            + " duplicates");
                }
                seen.add(text);
            }
        }
    }

    private static boolean isDottedModule(String module) {
        if (module.startsWith(".") || module.endsWith(".")
                || module.contains("..")) {
            return false;
        }
        for (String segment : module.split("\\.", -1)) {
            if (!segment.matches("[A-Za-z_][A-Za-z0-9_]*")) {
                return false;
            }
        }
        return true;
    }

    private static String formatLevel(double level) {
        return level == Math.rint(level)
            ? Long.toString((long) level)
            : Double.toString(level);
    }

    private static IllegalArgumentException failure(
        Path manifest,
        String reason
    ) {
        return new IllegalArgumentException(manifest + ": " + reason);
    }

    /** The EXTENSION_NAME constant a generated interface embeds. */
    private static String embeddedExtensionName(TypeElement type) {
        for (Element enclosed : type.getEnclosedElements()) {
            if (enclosed instanceof VariableElement variable
                    && variable.getSimpleName()
                        .contentEquals("EXTENSION_NAME")
                    && variable.getConstantValue() instanceof String value) {
                return value;
            }
        }
        return null;
    }

    /** metrics and dev.aither.metrics both become MetricsExtension. */
    private static String interfaceName(String extensionName) {
        String last = extensionName;
        int dot = last.lastIndexOf('.');
        if (dot >= 0 && dot + 1 < last.length()) {
            // Keep the whole name when the last segment is too short
            // to identify the extension on its own.
            String segment = last.substring(dot + 1);
            last = segment.length() >= 3 ? segment : extensionName;
        }
        StringBuilder name = new StringBuilder();
        for (String segment : last.split("[^A-Za-z0-9]+")) {
            if (!segment.isEmpty()) {
                name.append(Character.toUpperCase(segment.charAt(0)));
                name.append(segment.substring(1));
            }
        }
        if (name.length() == 0 || Character.isDigit(name.charAt(0))) {
            name.insert(0, "Aither");
        }
        return name.append("Extension").toString();
    }

    private String packageOf(Element element) {
        Element current = element;
        while (current != null
            && !(current instanceof PackageElement)) {
            current = current.getEnclosingElement();
        }
        return current == null
            ? ""
            : ((PackageElement) current).getQualifiedName().toString();
    }
}
