package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.util.Map;
import java.util.Objects;

/**
 * Normalized extension declaration document, read from an extension
 * manifest without loading or executing the extension.
 *
 * <p>This document is the contract every SDK and build tool consumes
 * to build its typed surface: manifest identity and version fields,
 * the compatibility gate result, and the normalized typed function
 * declaration. The Lua Runtime produces it; SDKs do not re-read the
 * extension's Lua files. A future SDK implements its typed interface
 * generation from this document alone, in whatever build tool that
 * language uses, the same way the Java Maven plugin and the
 * JavaScript type generator do today.
 *
 * <p>Reading a document evaluates the manifest and declaration
 * chunks in an empty environment, exactly as the loader evaluates
 * them. It is not static parsing and not a sandbox; the files remain
 * trusted code. The extension entrypoint is never evaluated and
 * {@code initialize}/{@code start} never run.
 *
 * @param name declared extension name
 * @param version extension version from the manifest
 * @param aitherVersion Aither version the extension targets
 * @param compatibility declared compatibility level
 * @param deprecated whether the compatibility level is deprecated
 * @param warning deprecation warning, or null when not deprecated
 * @param declaration normalized typed functions, or null when the
 *     extension declares none
 */
public record ExtensionDeclarationDocument(
    String name,
    String version,
    String aitherVersion,
    int compatibility,
    boolean deprecated,
    String warning,
    ExtensionDeclaration declaration
) {

    public ExtensionDeclarationDocument {
        Objects.requireNonNull(name, "name");
        Objects.requireNonNull(version, "version");
        Objects.requireNonNull(aitherVersion, "aitherVersion");
    }

    static ExtensionDeclarationDocument fromDocument(Object document) {
        if (!(document instanceof Map<?, ?> map)
            || !(map.get("name") instanceof String name)) {
            throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
                "Extension declaration reader did not return a document");
        }
        return new ExtensionDeclarationDocument(
            name,
            stringOrNull(map.get("version")),
            stringOrNull(map.get("aither_version")),
            map.get("compatibility") instanceof Number level
                ? level.intValue()
                : 0,
            Boolean.TRUE.equals(map.get("deprecated")),
            stringOrNull(map.get("warning")),
            ExtensionDeclaration.fromLoadMetadata(map));
    }

    private static String stringOrNull(Object value) {
        return value instanceof String text ? text : null;
    }
}
