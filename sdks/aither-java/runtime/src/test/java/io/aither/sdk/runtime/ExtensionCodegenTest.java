package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.lang.reflect.Method;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import javax.tools.JavaCompiler;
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
}
