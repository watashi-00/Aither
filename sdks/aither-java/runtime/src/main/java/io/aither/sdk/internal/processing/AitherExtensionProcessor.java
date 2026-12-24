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
import java.util.HashSet;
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

    private final Set<String> generated = new HashSet<>();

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
            String name = requiredString(manifestTable, "name", manifest);
            String version = requiredString(manifestTable, "version", manifest);
            Object compatibilityValue = manifestTable.get("compatibility");
            if (!(compatibilityValue instanceof Number compatibility)) {
                throw new IllegalArgumentException(
                    manifest + ": compatibility must be an integer");
            }
            Object functionsField = manifestTable.get("functions");
            if (!(functionsField instanceof String functionsModule)) {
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
            if (!generated.add(qualified)) {
                return;
            }
            String source = ExtensionCodegen.javaSource(
                name, version, compatibility.intValue(), declaration,
                packageName.isEmpty() ? "generated" : packageName,
                interfaceName, embeddedManifestPath(value));
            if (packageName.isEmpty()) {
                // The generated type lives beside the annotated code,
                // which may be in the default package.
                source = source.replaceFirst(
                    "package generated;\n\n", "");
            }
            JavaFileObject file = processingEnv.getFiler()
                .createSourceFile(qualified, element);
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

    private static String requiredString(
        Map<String, Object> table,
        String field,
        Path manifest
    ) {
        if (table.get(field) instanceof String text) {
            return text;
        }
        throw new IllegalArgumentException(
            manifest + ": " + field + " must be a string");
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
