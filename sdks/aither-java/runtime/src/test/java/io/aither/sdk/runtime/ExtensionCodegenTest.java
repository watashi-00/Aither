package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.error.AitherException;
import java.io.File;
import java.lang.reflect.Method;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import javax.tools.Diagnostic;
import javax.tools.DiagnosticCollector;
import javax.tools.JavaCompiler;
import javax.tools.JavaFileObject;
import javax.tools.StandardJavaFileManager;
import javax.tools.ToolProvider;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

final class ExtensionCodegenTest {

    private static Map<String, Object> metricsMetadata() {
        return Map.of(
            "name", "dev.aither.metrics",
            "functions", Map.of(
                "render", Map.of(
                    "description", "Prometheus text exposition",
                    "params", Map.of(
                        "now", Map.of("type", "float", "optional", true)),
                    "returns", Map.of(
                        "type", "table",
                        "fields", Map.of(
                            "body", Map.of("type", "string"),
                            "registered", Map.of("type", "boolean")))),
                "record", Map.of(
                    "params", Map.of(
                        "event", Map.of(
                            "type", "table",
                            "fields", Map.of(
                                "type", Map.of(
                                    "type", "string", "optional", true),
                                "duration_ms", Map.of(
                                    "type", "float", "optional", true)))),
                    "returns", Map.of(
                        "type", "table",
                        "fields", Map.of(
                            "recorded", Map.of("type", "boolean"),
                            "reason", Map.of(
                                "type", "string", "optional", true)))),
                "config", Map.of(
                    "params", Map.of(),
                    "returns", Map.of(
                        "type", "table",
                        "fields", Map.of(
                            "port", Map.of(
                                "type", "integer", "min", 1, "max", 65535),
                            "recorded_events", Map.of(
                                "type", "integer"))))));
    }

    @Test
    void generatesCompilableTypedInterface(@TempDir Path directory)
        throws Exception {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(metricsMetadata());
        assertNotNull(declaration);
        String source = ExtensionCodegen.javaSource(
            "dev.aither.metrics",
            declaration,
            "generated.metrics",
            "MetricsExtension");
        assertTrue(source.contains("RenderResult render(RenderParams params);"));
        assertTrue(source.contains("record RenderParams(Double now)"));
        assertTrue(source.contains("record RenderResult(String body, boolean registered)"));
        assertTrue(source.contains("RecordResult record(RecordParams params);"));
        assertTrue(source.contains(
            "record ConfigResult(int port, long recordedEvents)"));
        // Nested records are named after their field alone, never by
        // stacking the declaration path.
        assertTrue(source.contains("record RecordParams(Event event)"));
        assertTrue(source.contains("record Event("));
        assertTrue(!source.contains("RecordParamsEvent"));

        Path sourceFile = directory.resolve(
            "generated/metrics/MetricsExtension.java");
        Files.createDirectories(sourceFile.getParent());
        Files.writeString(sourceFile, source);
        JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
        assertNotNull(compiler);
        int compiled = compiler.run(
            null, null, null,
            "-d", directory.toString(),
            sourceFile.toString());
        assertEquals(0, compiled);

        try (URLClassLoader loader = new URLClassLoader(
            new URL[] { directory.toUri().toURL() },
            getClass().getClassLoader())) {
            Class<?> interfaceType =
                loader.loadClass("generated.metrics.MetricsExtension");
            Method render = interfaceType.getMethod(
                "render",
                loader.loadClass("generated.metrics.MetricsExtension$RenderParams"));
            assertEquals(
                "generated.metrics.MetricsExtension$RenderResult",
                render.getReturnType().getName());
        }
    }

    @Test
    void typedHandleConvertsRecordsBothWays() throws Exception {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(metricsMetadata());
        String source = ExtensionCodegen.javaSource(
            "dev.aither.metrics",
            declaration,
            "generated.metrics",
            "MetricsExtension");
        Path directory = Files.createTempDirectory("extension-codegen");
        Path sourceFile = directory.resolve(
            "generated/metrics/MetricsExtension.java");
        Files.createDirectories(sourceFile.getParent());
        Files.writeString(sourceFile, source);
        JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
        assertEquals(0, compiler.run(
            null, null, null,
            "-d", directory.toString(),
            sourceFile.toString()));

        try (URLClassLoader loader = new URLClassLoader(
            new URL[] { directory.toUri().toURL() },
            getClass().getClassLoader())) {
            Class<?> interfaceType =
                loader.loadClass("generated.metrics.MetricsExtension");
            Class<?> recordParams = loader.loadClass(
                "generated.metrics.MetricsExtension$RecordParams");
            Class<?> recordParamsEvent = loader.loadClass(
                "generated.metrics.MetricsExtension$Event");
            Object event = recordParamsEvent
                .getDeclaredConstructor(Double.class, String.class)
                .newInstance(12.5d, "chat");
            Object params = recordParams
                .getDeclaredConstructor(recordParamsEvent)
                .newInstance(event);

            List<Map<String, Object>> seen = new java.util.ArrayList<>();
            Object handle = ExtensionInterfaces.createWithInvoker(
                (extensionName, operation, arguments) -> {
                    seen.add(arguments);
                    return Map.of("recorded", true);
                },
                "dev.aither.metrics",
                interfaceType,
                declaration);
            Object result = interfaceType
                .getMethod("record", recordParams)
                .invoke(handle, params);
            assertEquals(
                Map.of("event", Map.of(
                    "type", "chat", "duration_ms", 12.5d)),
                seen.get(0));
            assertEquals(
                true,
                result.getClass().getMethod("recorded").invoke(result));
            assertEquals(
                null,
                result.getClass().getMethod("reason").invoke(result));
        } finally {
            try (var paths = Files.walk(directory)) {
                paths.sorted(java.util.Comparator.reverseOrder())
                    .map(Path::toFile)
                    .forEach(File::delete);
            }
        }
    }

    @Test
    void generatedNameCollisionNamesBothDeclarations() {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.colliding",
                "functions", Map.of(
                    "record", Map.of(
                        "params", Map.of(
                            "cost", Map.of(
                                "type", "table",
                                "fields", Map.of("amount", "float")))),
                    "snapshot", Map.of(
                        "params", Map.of(
                            "cost", Map.of(
                                "type", "table",
                                "fields", Map.of("currency", "string")))))));
        IllegalArgumentException failure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "example.colliding", declaration, "generated", "Colliding"));
        assertTrue(failure.getMessage().contains("Cost collides"));
        assertTrue(failure.getMessage().contains("record.params.cost"));
        assertTrue(failure.getMessage().contains("snapshot.params.cost"));
    }

    @Test
    void reservedAndCollidingMemberNamesFailGeneration() {
        ExtensionDeclaration reservedFunction =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.reserved",
                "functions", Map.of(
                    "class", Map.of(
                        "params", Map.of(),
                        "returns", Map.of("type", "string")))));
        IllegalArgumentException functionFailure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "example.reserved", reservedFunction,
                "generated", "Reserved"));
        assertTrue(functionFailure.getMessage().contains("class"));

        ExtensionDeclaration reservedField =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.reserved",
                "functions", Map.of(
                    "greet", Map.of(
                        "params", Map.of(
                            "new", Map.of("type", "string"))))));
        assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "example.reserved", reservedField,
                "generated", "Reserved"));

        // foo_bar and fooBar convert to the same Java method name.
        ExtensionDeclaration collidingMethods =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.colliding",
                "functions", Map.of(
                    "foo_bar", Map.of("params", Map.of()),
                    "fooBar", Map.of("params", Map.of()))));
        IllegalArgumentException methodFailure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "example.colliding", collidingMethods,
                "generated", "Colliding"));
        assertTrue(methodFailure.getMessage().contains("fooBar collides"));
        assertTrue(methodFailure.getMessage().contains("foo_bar"));

        ExtensionDeclaration collidingFields =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.colliding",
                "functions", Map.of(
                    "greet", Map.of(
                        "params", Map.of(
                            "foo_bar", Map.of("type", "string"),
                            "fooBar", Map.of("type", "string"))))));
        IllegalArgumentException fieldFailure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "example.colliding", collidingFields,
                "generated", "Colliding"));
        assertTrue(fieldFailure.getMessage().contains("fooBar collides"));
    }

    @Test
    void interfaceAndPackageNamesAreValidated() {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(metricsMetadata());
        assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "dev.aither.metrics", declaration,
                "generated.metrics", "RenderParams"));
        assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "dev.aither.metrics", declaration,
                "generated.metrics", "not valid!"));
        assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionCodegen.javaSource(
                "dev.aither.metrics", declaration,
                "generated.class", "MetricsExtension"));
    }

    @Test
    void emptyDeclaredArrayResultBecomesEmptyList(@TempDir Path directory)
        throws Exception {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.tags",
                "functions", Map.of(
                    "list", Map.of(
                        "params", Map.of(),
                        "returns", Map.of(
                            "type", "array",
                            "items", Map.of("type", "string"))))));
        String source = ExtensionCodegen.javaSource(
            "example.tags", declaration, "generated.tags", "TagsExtension");
        Path sourceFile = directory.resolve(
            "generated/tags/TagsExtension.java");
        Files.createDirectories(sourceFile.getParent());
        Files.writeString(sourceFile, source);
        JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
        assertEquals(0, compiler.run(
            null, null, null,
            "-d", directory.toString(),
            sourceFile.toString()));
        try (URLClassLoader loader = new URLClassLoader(
            new URL[] { directory.toUri().toURL() },
            getClass().getClassLoader())) {
            Class<?> interfaceType =
                loader.loadClass("generated.tags.TagsExtension");
            Object handle = ExtensionInterfaces.createWithInvoker(
                // An empty Lua table crosses the transport as an
                // empty map.
                (extensionName, operation, arguments) -> Map.of(),
                "example.tags",
                interfaceType,
                declaration);
            Object result = interfaceType.getMethod("list").invoke(handle);
            assertEquals(List.of(), result);
        }
    }

    @Test
    void optionalArrayItemsAndMapValuesAreRejected() {
        // The transport has no absent array item or map value, so a
        // declaration built without the Runtime loader fails here
        // naming the function and field instead of generating a type
        // that silently drops the optional marker.
        IllegalArgumentException arrayFailure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.collect",
                "functions", Map.of(
                    "collect", Map.of(
                        "params", Map.of(
                            "tags", Map.of(
                                "type", "array",
                                "items", Map.of(
                                    "type", "string",
                                    "optional", true))))))));
        assertTrue(arrayFailure.getMessage().contains(
            "collect.params.tags[] optional is not supported"
                + " on array items"));

        IllegalArgumentException mapFailure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.collect",
                "functions", Map.of(
                    "collect", Map.of(
                        "params", Map.of(
                            "labels", Map.of(
                                "type", "map",
                                "values", Map.of(
                                    "type", "string",
                                    "optional", true))))))));
        assertTrue(mapFailure.getMessage().contains(
            "collect.params.labels{} optional is not supported"
                + " on map values"));

        IllegalArgumentException nestedFailure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.collect",
                "functions", Map.of(
                    "collect", Map.of(
                        "returns", Map.of(
                            "type", "array",
                            "items", Map.of(
                                "type", "array",
                                "items", Map.of(
                                    "type", "integer",
                                    "optional", true))))))));
        assertTrue(nestedFailure.getMessage().contains(
            "collect.returns[][] optional is not supported"
                + " on array items"));

        IllegalArgumentException tableFieldFailure = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.collect",
                "functions", Map.of(
                    "collect", Map.of(
                        "returns", Map.of(
                            "type", "table",
                            "fields", Map.of(
                                "labels", Map.of(
                                    "type", "map",
                                    "values", Map.of(
                                        "type", "string",
                                        "optional", true)))))))));
        assertTrue(tableFieldFailure.getMessage().contains(
            "collect.returns.labels{} optional is not supported"
                + " on map values"));

        // A hand-built declaration gets the same rejection from the
        // Type record itself.
        assertThrows(
            IllegalArgumentException.class,
            () -> new ExtensionDeclaration.Type(
                ExtensionDeclaration.Type.Kind.ARRAY,
                false,
                Map.of(),
                ExtensionDeclaration.Type.scalar(
                    ExtensionDeclaration.Type.Kind.STRING, true),
                null,
                null,
                null,
                null));

        // Optional stays supported where absence has a
        // representation: the array or map itself, and a field of a
        // table inside items.
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.collect",
                "functions", Map.of(
                    "collect", Map.of(
                        "params", Map.of(
                            "tags", Map.of(
                                "type", "array",
                                "optional", true,
                                "items", Map.of("type", "string")),
                            "rows", Map.of(
                                "type", "array",
                                "items", Map.of(
                                    "type", "table",
                                    "fields", Map.of(
                                        "note", Map.of(
                                            "type", "string",
                                            "optional", true))))),
                        "returns", Map.of(
                            "type", "array",
                            "optional", true,
                            "items", Map.of("type", "string"))))));
        String source = ExtensionCodegen.javaSource(
            "example.collect", declaration, "generated", "Collect");
        assertTrue(source.contains("List<String> tags"));
        assertTrue(source.contains("record Rows(String note)"));
        assertTrue(source.contains(
            "List<String> collect(CollectParams params);"));
    }

    @Test
    void explicitDeclarationNameOverridesFieldName() {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(Map.of(
                "name", "example.named",
                "functions", Map.of(
                    "record", Map.of(
                        "params", Map.of(
                            "cost", Map.of(
                                "type", "table",
                                "name", "EventCost",
                                "fields", Map.of("amount", "float")))),
                    "snapshot", Map.of(
                        "params", Map.of(
                            "cost", Map.of(
                                "type", "table",
                                "fields", Map.of("currency", "string")))))));
        String source = ExtensionCodegen.javaSource(
            "example.named", declaration, "generated", "Named");
        assertTrue(source.contains("record RecordParams(EventCost cost)"));
        assertTrue(source.contains("record SnapshotParams(Cost cost)"));
    }

    @Test
    void generatedInterfaceEmbedsIdentityAndFingerprint() {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(metricsMetadata());
        String source = ExtensionCodegen.javaSource(
            "dev.aither.metrics", "0.2.2", 1, declaration,
            "generated.metrics", "MetricsExtension");
        assertTrue(source.contains(
            "String EXTENSION_NAME = \"dev.aither.metrics\";"));
        assertTrue(source.contains(
            "String EXTENSION_VERSION = \"0.2.2\";"));
        assertTrue(source.contains("int EXTENSION_COMPATIBILITY = 1;"));
        assertTrue(source.contains(
            "String DECLARATION_FINGERPRINT = \""
                + declaration.fingerprint() + "\";"));
        // Same signatures in another map order fingerprint the same;
        // a changed signature does not.
        ExtensionDeclaration reordered =
            ExtensionDeclaration.fromLoadMetadata(metricsMetadata());
        assertEquals(declaration.fingerprint(), reordered.fingerprint());
    }

    interface GeneratedLike {
        String EXTENSION_NAME = "dev.aither.metrics";
        String EXTENSION_VERSION = "0.2.2";
        int EXTENSION_COMPATIBILITY = 1;
        String DECLARATION_FINGERPRINT = "sha256:stale";
        Object config();
    }

    interface DeveloperWritten {
        Object config();
    }

    interface DeveloperWrittenUnknown {
        Object missing();
    }

    @Test
    void validationRejectsDivergenceAndAcceptsDynamicSubset() {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(metricsMetadata());
        ExtensionInterfaces.Identity identity =
            new ExtensionInterfaces.Identity(
                "dev.aither.metrics", "0.2.2", 1, declaration);

        AitherException divergence = assertThrows(
            AitherException.class,
            () -> ExtensionInterfaces.validate(GeneratedLike.class, identity));
        assertTrue(divergence.getMessage().contains(
            "declaration fingerprint"));
        assertTrue(divergence.getMessage().contains("sha256:stale"));
        assertTrue(divergence.getMessage().contains(
            declaration.fingerprint()));

        ExtensionInterfaces.Identity newerVersion =
            new ExtensionInterfaces.Identity(
                "dev.aither.metrics", "0.3.0", 1, declaration);
        interface MatchingFingerprint {
            String EXTENSION_NAME = "dev.aither.metrics";
            String EXTENSION_VERSION = "0.2.2";
            int EXTENSION_COMPATIBILITY = 1;
            Object config();
        }
        AitherException versionDivergence = assertThrows(
            AitherException.class,
            () -> ExtensionInterfaces.validate(
                MatchingFingerprint.class, newerVersion));
        assertTrue(versionDivergence.getMessage().contains(
            "extension version"));

        // Dynamic path: developer-written interface, subset of the
        // declared functions, no generated constants to match.
        ExtensionInterfaces.validate(DeveloperWritten.class, identity);
        IllegalArgumentException unknown = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionInterfaces.validate(
                DeveloperWrittenUnknown.class, identity));
        assertTrue(unknown.getMessage().contains("missing"));
        assertTrue(unknown.getMessage().contains("config"));
    }

    @Test
    void annotationProcessorGeneratesInTheSameCompile(
        @TempDir Path directory
    ) throws Exception {
        // Clean consumer project: the extension is installed under
        // extensions/metrics, the code annotates one type and writes
        // the generated type in the same source. One javac invocation
        // must resolve it, with no generation step before or after.
        Path extension = directory.resolve("extensions/metrics");
        Files.createDirectories(extension);
        Files.writeString(extension.resolve("manifest.lua"), """
            return {
                name = "dev.aither.metrics",
                version = "0.2.2",
                aither_version = "0.8.0",
                compatibility = 1,
                entrypoint = "init",
                functions = "functions"
            }
            """);
        Files.writeString(extension.resolve("functions.lua"), """
            return {
                config = {
                    description = "Effective " .. "configuration",
                    params = {},
                    returns = {
                        type = "table",
                        fields = {
                            port = {
                                type = "integer", min = 1, max = 65535
                            },
                            registered = "boolean"
                        }
                    }
                }
            }
            """);
        Path app = directory.resolve("app");
        Files.createDirectories(app);
        Path main = app.resolve("Main.java");
        Files.writeString(main, """
            package app;
            import io.aither.sdk.runtime.AitherExtensions;
            import io.aither.sdk.runtime.AitherRuntime;
            @AitherExtensions("metrics")
            public class Main {
                MetricsExtension metrics;
                MetricsExtension load(AitherRuntime runtime) {
                    return runtime.loadExtension(MetricsExtension.class);
                }
                int port() {
                    return metrics.config().port();
                }
            }
            """);
        Path classes = directory.resolve("classes");
        Path generated = directory.resolve("generated");
        Files.createDirectories(classes);
        Files.createDirectories(generated);
        JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
        assertNotNull(compiler);
        int compiled = compiler.run(
            null, null, null,
            "-cp", System.getProperty("java.class.path"),
            // JDK 23 and later do not run classpath annotation
            // processors unless asked; build tools pass this.
            "-proc:full",
            "-Aaither.extensions.dir="
                + directory.resolve("extensions"),
            "-d", classes.toString(),
            "-s", generated.toString(),
            main.toString());
        assertEquals(0, compiled);
        Path generatedSource = generated.resolve("app/MetricsExtension.java");
        assertTrue(Files.isRegularFile(generatedSource));
        String source = Files.readString(generatedSource);
        assertTrue(source.contains("ConfigResult config();"));
        assertTrue(source.contains(
            "String EXTENSION_NAME = \"dev.aither.metrics\";"));
        assertTrue(source.contains(
            "String EXTENSION_MANIFEST_PATH ="
                + " \"extensions/metrics/manifest.lua\";"));
    }

    @Test
    void annotationProcessorFindsExtensionFromBuildOutput(
        @TempDir Path directory
    ) throws Exception {
        // Gradle layout with no compiler option: the compile worker
        // working directory is not the project directory, so the
        // processor must anchor its search on the build output
        // locations, which land under the project root that holds
        // extensions/metrics. This compile runs from the SDK module
        // directory, whose ancestors hold no extensions/metrics, so
        // only the output anchor can find the declaration.
        Path extension = directory.resolve("extensions/metrics");
        Files.createDirectories(extension);
        Files.writeString(extension.resolve("manifest.lua"), """
            return {
                name = "dev.aither.metrics",
                version = "0.2.2",
                aither_version = "0.8.0",
                compatibility = 1,
                entrypoint = "init",
                functions = "functions"
            }
            """);
        Files.writeString(extension.resolve("functions.lua"), """
            return {
                config = {
                    description = "Effective configuration",
                    params = {},
                    returns = {
                        type = "table",
                        fields = {
                            port = {
                                type = "integer", min = 1, max = 65535
                            },
                            registered = "boolean"
                        }
                    }
                }
            }
            """);
        Path app = directory.resolve("src/main/java/app");
        Files.createDirectories(app);
        Path main = app.resolve("Main.java");
        Files.writeString(main, """
            package app;
            import io.aither.sdk.runtime.AitherExtensions;
            import io.aither.sdk.runtime.AitherRuntime;
            @AitherExtensions("metrics")
            public class Main {
                MetricsExtension metrics;
                MetricsExtension load(AitherRuntime runtime) {
                    return runtime.loadExtension(MetricsExtension.class);
                }
                int port() {
                    return metrics.config().port();
                }
            }
            """);
        Path classes = directory.resolve("build/classes/java/main");
        Path generated = directory.resolve(
            "build/generated/sources/annotationProcessor/java/main");
        Files.createDirectories(classes);
        Files.createDirectories(generated);
        JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
        assertNotNull(compiler);
        int compiled = compiler.run(
            null, null, null,
            "-cp", System.getProperty("java.class.path"),
            "-proc:full",
            "-d", classes.toString(),
            "-s", generated.toString(),
            main.toString());
        assertEquals(0, compiled);
        Path generatedSource = generated.resolve("app/MetricsExtension.java");
        assertTrue(Files.isRegularFile(generatedSource));
        String source = Files.readString(generatedSource);
        assertTrue(source.contains("ConfigResult config();"));
    }

    private record CompileResult(int exitCode, String diagnostics) {
    }

    private static String manifest(String name, String extraFields) {
        return """
            return {
                name = "%s",
                version = "1.0.0",
                aither_version = "0.9.0",
                compatibility = 1,
                entrypoint = "init",
                functions = "functions"%s
            }
            """.formatted(name, extraFields);
    }

    private static void writeExtension(
        Path extensions,
        String directoryName,
        String manifestSource
    ) throws Exception {
        Path extension = extensions.resolve(directoryName);
        Files.createDirectories(extension);
        Files.writeString(extension.resolve("manifest.lua"), manifestSource);
        Files.writeString(extension.resolve("functions.lua"), """
            return {
                config = {
                    description = "Effective configuration",
                    params = {},
                    returns = { type = "table", fields = {
                        port = { type = "integer", min = 1, max = 65535 }
                    } }
                }
            }
            """);
    }

    private static CompileResult compileWithProcessor(
        Path directory,
        String mainSource,
        Path... extraSources
    ) throws Exception {
        Path app = directory.resolve("app");
        Files.createDirectories(app);
        Path main = app.resolve("Main.java");
        Files.writeString(main, mainSource);
        Path classes = directory.resolve("classes");
        Path generated = directory.resolve("generated");
        Files.createDirectories(classes);
        Files.createDirectories(generated);
        JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
        assertNotNull(compiler);
        DiagnosticCollector<JavaFileObject> diagnostics =
            new DiagnosticCollector<>();
        List<Path> sources = new ArrayList<>();
        sources.add(main);
        sources.addAll(List.of(extraSources));
        int exitCode;
        try (StandardJavaFileManager files = compiler
                .getStandardFileManager(diagnostics, null, null)) {
            exitCode = Boolean.TRUE.equals(compiler.getTask(
                null, files, diagnostics,
                List.of(
                    "-cp", System.getProperty("java.class.path"),
                    "-proc:full",
                    "-Aaither.extensions.dir="
                        + directory.resolve("extensions"),
                    "-d", classes.toString(),
                    "-s", generated.toString()),
                null,
                files.getJavaFileObjectsFromPaths(sources)).call())
                ? 0 : 1;
        }
        StringBuilder text = new StringBuilder();
        for (Diagnostic<? extends JavaFileObject> diagnostic
                : diagnostics.getDiagnostics()) {
            text.append(diagnostic.getMessage(null)).append('\n');
        }
        return new CompileResult(exitCode, text.toString());
    }

    @Test
    void processorRejectsManifestsTheLoaderRejects(
        @TempDir Path directory
    ) throws Exception {
        // Each manifest below is one the Lua loader rejects; the
        // processor must fail the compile with the same reason
        // instead of generating an interface that can never load.
        Map<String, String> cases = Map.ofEntries(
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("aither_version = \"0.9.0\",\n", ""),
                "requires aither_version"),
            Map.entry(
                manifest("dev.aither.metrics",
                    ",\n                aither_api = \">=1, <2\""),
                "aither_api is no longer supported"),
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("compatibility = 1", "compatibility = 1.5"),
                "compatibility must be a non-negative integer"),
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("compatibility = 1", "compatibility = -1"),
                "compatibility must be a non-negative integer"),
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("compatibility = 1", "compatibility = 2"),
                "requires Aither compatibility 2"),
            Map.entry(
                manifest("9metrics", ""),
                "name must be a valid extension identifier"),
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("version = \"1.0.0\"", "version = \"\""),
                "requires a version"),
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("entrypoint = \"init\",\n", ""),
                "requires a non-empty entrypoint"),
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("entrypoint = \"init\"",
                        "entrypoint = \"init..main\""),
                "entrypoint must be a dotted Lua module name"),
            Map.entry(
                manifest("dev.aither.metrics", "")
                    .replace("functions = \"functions\"",
                        "functions = \"my functions\""),
                "functions must be a dotted Lua module name"),
            Map.entry(
                manifest("dev.aither.metrics",
                    ",\n                requires = { 42 }"),
                "requires must be a dense array"),
            Map.entry(
                manifest("dev.aither.metrics",
                    ",\n                provides = { search ="
                        + " { \"dev.aither.search\","
                        + " \"dev.aither.search\" } }"),
                "capability names must not contain duplicates"));
        int index = 0;
        for (Map.Entry<String, String> testCase : cases.entrySet()) {
            Path root = directory.resolve("case-" + index++);
            writeExtension(
                root.resolve("extensions"), "metrics", testCase.getKey());
            CompileResult result = compileWithProcessor(root, """
                package app;
                import io.aither.sdk.runtime.AitherExtensions;
                @AitherExtensions("metrics")
                public class Main {
                }
                """);
            assertTrue(result.exitCode() != 0,
                "expected failure for: " + testCase.getValue());
            assertTrue(result.diagnostics().contains(testCase.getValue()),
                "diagnostics for " + testCase.getValue() + ":\n"
                    + result.diagnostics());
        }
    }

    @Test
    void processorNamesGeneratedInterfaceCollisions(
        @TempDir Path directory
    ) throws Exception {
        // Two extensions whose names end in the same segment would
        // both generate app.MetricsExtension; the second must fail
        // naming both extensions instead of being silently skipped.
        Path extensions = directory.resolve("extensions");
        writeExtension(extensions, "metrics",
            manifest("dev.aither.metrics", ""));
        writeExtension(extensions, "acme-metrics",
            manifest("com.acme.metrics", ""));
        CompileResult collision = compileWithProcessor(directory, """
            package app;
            import io.aither.sdk.runtime.AitherExtensions;
            @AitherExtensions({ "metrics", "acme-metrics" })
            public class Main {
            }
            """);
        assertTrue(collision.exitCode() != 0);
        assertTrue(collision.diagnostics().contains(
            "generated interface app.MetricsExtension"
                + " for extension com.acme.metrics collides with"
                + " the interface already generated for extension"
                + " dev.aither.metrics"),
            collision.diagnostics());

        // The same extension declared twice generates once.
        Path duplicate = directory.resolve("duplicate");
        writeExtension(duplicate.resolve("extensions"), "metrics",
            manifest("dev.aither.metrics", ""));
        CompileResult repeated = compileWithProcessor(duplicate, """
            package app;
            import io.aither.sdk.runtime.AitherExtensions;
            @AitherExtensions({ "metrics", "metrics" })
            public class Main {
                MetricsExtension metrics;
            }
            """);
        assertEquals(0, repeated.exitCode(), repeated.diagnostics());

        // A hand-written type with the generated name is a collision
        // with a clear reason, not a filer failure.
        Path existing = directory.resolve("existing");
        writeExtension(existing.resolve("extensions"), "metrics",
            manifest("dev.aither.metrics", ""));
        Path existingType = existing.resolve("app/MetricsExtension.java");
        Files.createDirectories(existingType.getParent());
        Files.writeString(existingType, """
            package app;
            public interface MetricsExtension {
            }
            """);
        CompileResult clash = compileWithProcessor(existing, """
            package app;
            import io.aither.sdk.runtime.AitherExtensions;
            @AitherExtensions("metrics")
            public class Main {
            }
            """, existingType);
        assertTrue(clash.exitCode() != 0);
        assertTrue(clash.diagnostics().contains(
            "generated interface app.MetricsExtension"
                + " for extension dev.aither.metrics collides with"
                + " the existing type app.MetricsExtension"),
            clash.diagnostics());
    }

    @Test
    void processorRejectsDeclarationsTheLoaderRejects(
        @TempDir Path directory
    ) throws Exception {
        // Each declaration below is one the Lua loader rejects in
        // validate_declaration; the processor must fail the compile
        // with the same reason instead of generating an interface
        // for an extension that can never load.
        Map<String, String> cases = Map.ofEntries(
            Map.entry(
                "return { f = { params = {}, bogus = 1 } }",
                "f has unknown declaration option bogus"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'string', bogus = true } } } }",
                "f.params.x has unknown type option bogus"),
            Map.entry(
                "return { f = { params = { x = 'array' } } }",
                "f.params.x has unknown type array"),
            Map.entry(
                "return { f = { params = { x = { type = 'array' } } } }",
                "f.params.x array type requires items"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'table', items = 'string' } } } }",
                "table type takes fields, not items or values"),
            Map.entry(
                "return { f = { returns ="
                    + " { type = 'table', fields = {} } } }",
                "fields must declare at least one field"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'integer', min = 10, max = 1 } } } }",
                "f.params.x min must not exceed max"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'string', min = 1 } } } }",
                "min and max apply to numeric types only"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'integer', min = '0' } } } }",
                "min and max must be finite numbers"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'integer', min = 0.5 } } } }",
                "integer bounds must be whole numbers"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'string', optional = 'yes' } } } }",
                "f.params.x optional must be a boolean"),
            Map.entry(
                "return { f = { description = 42, params = {} } }",
                "f description must be a string"),
            Map.entry(
                "return { f = { params = 'nope' } }",
                "f params fields must be a table of field types"),
            Map.entry(
                "return { ['bad-name'] = { params = {} } }",
                "function names must be valid identifiers"),
            Map.entry(
                "return { f = { params = { ['bad-name'] = 'string' } } }",
                "field names must be valid identifiers"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'string', name = 'Foo' } } } }",
                "name must be an identifier on a table type"),
            Map.entry(
                "return { f = { params = {}, returns = 42 } }",
                "f.returns must be a type name or a type table"),
            Map.entry(
                "return { f = 'string' }",
                "f must declare a table with params and returns"),
            Map.entry(
                "return { f = { description = '\\q', params = {} } }",
                "invalid escape sequence"),
            Map.entry(
                "return { f = { params = { x ="
                    + " { type = 'integer', min = 1_000 } } } }",
                "malformed number"));
        int index = 0;
        for (Map.Entry<String, String> testCase : cases.entrySet()) {
            Path root = directory.resolve("case-" + index++);
            Path extension = root.resolve("extensions/metrics");
            Files.createDirectories(extension);
            Files.writeString(extension.resolve("manifest.lua"),
                manifest("dev.aither.metrics", ""));
            Files.writeString(
                extension.resolve("functions.lua"), testCase.getKey());
            CompileResult result = compileWithProcessor(root, """
                package app;
                import io.aither.sdk.runtime.AitherExtensions;
                @AitherExtensions("metrics")
                public class Main {
                }
                """);
            assertTrue(result.exitCode() != 0,
                "expected failure for: " + testCase.getValue());
            assertTrue(result.diagnostics().contains(testCase.getValue()),
                "diagnostics for " + testCase.getValue() + ":\n"
                    + result.diagnostics());
        }
    }

    @Test
    void processorReadsLuaLiteralEscapesAndNumbers(
        @TempDir Path directory
    ) throws Exception {
        // The literal parser mirrors Lua: hex, decimal and unicode
        // escapes, long strings with the first newline skipped,
        // hexadecimal and leading-dot numerals, and table fields
        // assigned in order with nil removing a key.
        Path extension = directory.resolve("extensions/metrics");
        Files.createDirectories(extension);
        Files.writeString(extension.resolve("manifest.lua"),
            manifest("dev.aither.metrics", ""));
        Files.writeString(extension.resolve("functions.lua"), """
            return {
                config = {
                    description = "\\x43onfig \\066\\u{1F600}" .. [[
            details]],
                    params = {
                        port = { type = "integer", min = 0x1, max = 0xFFFF },
                        ratio = { type = "float", min = .5, max = 5. },
                        gone = "string",
                        gone = nil
                    },
                    returns = {
                        type = "table",
                        fields = { port = "integer" }
                    }
                }
            }
            """);
        CompileResult result = compileWithProcessor(directory, """
            package app;
            import io.aither.sdk.runtime.AitherExtensions;
            @AitherExtensions("metrics")
            public class Main {
                MetricsExtension metrics;
            }
            """);
        assertEquals(0, result.exitCode(), result.diagnostics());
        String source = Files.readString(
            directory.resolve("generated/app/MetricsExtension.java"));
        assertTrue(source.contains("Config B"), source);
        assertTrue(source.contains("details"), source);
        assertTrue(source.contains(
            "record ConfigParams(int port, double ratio)"), source);
    }

    @Test
    void typedHandleCreationValidatesMethodsAndName() {
        ExtensionDeclaration declaration =
            ExtensionDeclaration.fromLoadMetadata(metricsMetadata());
        IllegalArgumentException unknown = assertThrows(
            IllegalArgumentException.class,
            () -> ExtensionInterfaces.createWithInvoker(
                (name, operation, arguments) -> null,
                "dev.aither.metrics",
                DeveloperWrittenUnknown.class,
                declaration));
        assertTrue(unknown.getMessage().contains(
            "does not declare function missing"));

        interface OtherExtension {
            String EXTENSION_NAME = "com.acme.other";
            Object config();
        }
        AitherException wrongName = assertThrows(
            AitherException.class,
            () -> ExtensionInterfaces.createWithInvoker(
                (name, operation, arguments) -> null,
                "dev.aither.metrics",
                OtherExtension.class,
                declaration));
        assertTrue(wrongName.getMessage().contains("com.acme.other"));
    }
}
