package io.aither.sdk.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.error.AitherException;
import java.util.Map;
import org.junit.jupiter.api.Test;

class ExtensionDeclarationDocumentTest {

    @Test
    void parsesTheNormalizedDocument() {
        ExtensionDeclarationDocument document =
            ExtensionDeclarationDocument.fromDocument(Map.of(
                "name", "metrics",
                "version", "0.2.2",
                "aither_version", "0.8.0",
                "compatibility", 1L,
                "deprecated", false,
                "functions", Map.of(
                    "render", Map.of(
                        "description", "Prometheus text exposition",
                        "params", Map.of(),
                        "returns", Map.of(
                            "type", "table",
                            "fields", Map.of(
                                "body", Map.of("type", "string")))))));
        assertEquals("metrics", document.name());
        assertEquals("0.2.2", document.version());
        assertEquals("0.8.0", document.aitherVersion());
        assertEquals(1, document.compatibility());
        assertFalse(document.deprecated());
        assertNull(document.warning());
        assertTrue(document.declaration().functions()
            .containsKey("render"));
    }

    @Test
    void extensionWithoutDeclarationHasNullDeclaration() {
        ExtensionDeclarationDocument document =
            ExtensionDeclarationDocument.fromDocument(Map.of(
                "name", "plain",
                "version", "1.0.0",
                "aither_version", "0.8.0",
                "compatibility", 1L,
                "deprecated", true,
                "warning", "deprecated"));
        assertNull(document.declaration());
        assertTrue(document.deprecated());
        assertEquals("deprecated", document.warning());
    }

    @Test
    void malformedDocumentFails() {
        assertThrows(
            AitherException.class,
            () -> ExtensionDeclarationDocument.fromDocument(Map.of()));
        assertThrows(
            AitherException.class,
            () -> ExtensionDeclarationDocument.fromDocument(null));
    }
}
