package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/**
 * Typed function declaration of a loaded extension, as declared in the
 * extension's Lua declaration file and carried in its load metadata.
 *
 * <p>The extension developer only writes the declaration. The SDK reads
 * it from the load metadata and builds typed interfaces from it, so host
 * code calls extension functions through generated Java types instead of
 * untyped maps. Adding a function does not raise the extension
 * compatibility level; changing an existing signature does.
 */
public record ExtensionDeclaration(Map<String, Function> functions) {

    public ExtensionDeclaration {
        functions = Map.copyOf(Objects.requireNonNull(functions, "functions"));
    }

    /** One declared extension function. */
    public record Function(
        String name,
        String description,
        Map<String, Type> params,
        Type returns
    ) {
        public Function {
            Objects.requireNonNull(name, "name");
            params = Map.copyOf(Objects.requireNonNull(params, "params"));
        }
    }

    /** A declared type from the closed set the transport carries. */
    public record Type(
        Kind kind,
        boolean optional,
        Map<String, Type> fields,
        Type items,
        Type values,
        Double min,
        Double max,
        String name
    ) {
        public Type {
            Objects.requireNonNull(kind, "kind");
            fields = fields == null ? Map.of() : Map.copyOf(fields);
            // Optional means the value may be absent, which only a
            // parameter, a table field and the return value can
            // represent. The transport has no absent array item (a
            // null item becomes a hole in the Lua table, not a dense
            // array) and no absent map value (a null value becomes a
            // missing key), so the Runtime loader rejects optional on
            // array items and map values. The same rejection applies
            // here so a declaration built without the loader cannot
            // promise values the transport silently drops.
            if (items != null && items.optional()) {
                throw new IllegalArgumentException(
                    "Extension function declaration is invalid: optional"
                        + " is not supported on array items: the transport"
                        + " has no absent array item; declare optional on"
                        + " the containing array itself, or wrap each item"
                        + " in a table with optional fields");
            }
            // The same shape the loader requires, so a hand-built
            // declaration cannot promise a type the transport or the
            // generator cannot represent.
            switch (kind) {
                case ARRAY -> {
                    if (items == null) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid:"
                                + " array type requires items");
                    }
                    if (!fields.isEmpty() || values != null) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid:"
                                + " array type takes items, not fields"
                                + " or values");
                    }
                }
                case MAP -> {
                    if (values == null) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid:"
                                + " map type requires values");
                    }
                    if (!fields.isEmpty() || items != null) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid:"
                                + " map type takes values, not fields"
                                + " or items");
                    }
                }
                case TABLE -> {
                    if (items != null || values != null) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid:"
                                + " table type takes fields, not items"
                                + " or values");
                    }
                }
                default -> {
                    if (!fields.isEmpty() || items != null
                            || values != null) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid: "
                                + kind.name().toLowerCase(
                                    java.util.Locale.ROOT)
                                + " type takes no fields, items or values");
                    }
                }
            }
            if (name != null && (kind != Kind.TABLE
                    || !name.matches("[A-Za-z_][A-Za-z0-9_]*"))) {
                throw new IllegalArgumentException(
                    "Extension function declaration is invalid: name"
                        + " must be an identifier on a table type");
            }
            if (min != null || max != null) {
                if (kind != Kind.INTEGER && kind != Kind.FLOAT
                        && kind != Kind.NUMBER) {
                    throw new IllegalArgumentException(
                        "Extension function declaration is invalid: min"
                            + " and max apply to numeric types only");
                }
                for (Double bound : new Double[] { min, max }) {
                    if (bound != null && !Double.isFinite(bound)) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid:"
                                + " min and max must be finite numbers");
                    }
                    if (bound != null && kind == Kind.INTEGER
                            && bound != Math.rint(bound)) {
                        throw new IllegalArgumentException(
                            "Extension function declaration is invalid:"
                                + " integer bounds must be whole numbers");
                    }
                }
                if (min != null && max != null && min > max) {
                    throw new IllegalArgumentException(
                        "Extension function declaration is invalid: min"
                            + " must not exceed max");
                }
            }
            if (values != null && values.optional()) {
                throw new IllegalArgumentException(
                    "Extension function declaration is invalid: optional"
                        + " is not supported on map values: the transport"
                        + " has no absent map value; declare optional on"
                        + " the containing map itself, or wrap each value"
                        + " in a table with optional fields");
            }
        }

        /** Declared type kinds. */
        public enum Kind {
            STRING,
            INTEGER,
            FLOAT,
            NUMBER,
            BOOLEAN,
            TABLE,
            ARRAY,
            MAP
        }

        static Type scalar(Kind kind, boolean optional) {
            return new Type(kind, optional, Map.of(), null, null, null, null, null);
        }

        /** Whether the declared bounds fit in a Java int. */
        public boolean fitsInt() {
            return min != null && max != null
                && min >= Integer.MIN_VALUE && max <= Integer.MAX_VALUE;
        }
    }

    /**
     * Parses the declaration carried in extension load metadata.
     *
     * <p>The same contract the Lua loader validates in
     * {@code aither.core.extensions.functions} is validated here, so a
     * declaration that reaches this parser without the loader (the
     * annotation processor reads the literal declaration file at
     * compile time) is rejected with the loader's reason instead of
     * generating a typed interface for an extension that can never
     * load. Both the raw declaration form (type name shorthands,
     * absent params) and the normalized form the loader carries in
     * load metadata are accepted; anything the loader rejects is
     * rejected here.
     *
     * @param metadata one entry of the list returned when loading
     *     extensions, or the map returned when loading one extension
     * @return the declaration, or null when the extension declares none
     */
    public static ExtensionDeclaration fromLoadMetadata(Object metadata) {
        if (!(metadata instanceof Map<?, ?> map)) {
            return null;
        }
        Object functions = map.get("functions");
        if (!(functions instanceof Map<?, ?> functionMap)
            || functionMap.isEmpty()) {
            return null;
        }
        String extensionName = map.get("name") instanceof String text
            ? text
            : "unknown";
        Map<String, Function> parsed = new LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : functionMap.entrySet()) {
            if (!(entry.getKey() instanceof String name)
                    || !isIdentifier(name)) {
                throw declarationError(extensionName,
                    "function names must be valid identifiers");
            }
            if (!(entry.getValue() instanceof Map<?, ?> function)) {
                throw declarationError(extensionName,
                    name + " must declare a table with params and returns");
            }
            for (Object key : function.keySet()) {
                if (!"description".equals(key)
                        && !"params".equals(key)
                        && !"returns".equals(key)) {
                    throw declarationError(extensionName,
                        name + " has unknown declaration option " + key);
                }
            }
            String description = null;
            if (function.containsKey("description")) {
                if (!(function.get("description") instanceof String text)) {
                    throw declarationError(extensionName,
                        name + " description must be a string");
                }
                description = text;
            }
            Map<String, Type> params = new LinkedHashMap<>();
            if (function.containsKey("params")) {
                if (!(function.get("params") instanceof Map<?, ?> paramMap)) {
                    throw declarationError(extensionName,
                        name + " params fields must be a table of field"
                            + " types");
                }
                params = parseFields(
                    extensionName, name + ".params", paramMap, 1, true);
            }
            Type returns = function.containsKey("returns")
                ? parseType(
                    extensionName, function.get("returns"),
                    name + ".returns", 1, null)
                : null;
            parsed.put(name, new Function(name, description, params, returns));
        }
        return new ExtensionDeclaration(parsed);
    }

    private static final int MAX_DEPTH = 8;

    private static final java.util.Set<String> TYPE_OPTIONS =
        java.util.Set.of(
            "type", "optional", "fields", "items", "values",
            "min", "max", "name");

    private static IllegalArgumentException declarationError(
        String extensionName,
        String detail
    ) {
        return new IllegalArgumentException(
            "Extension " + extensionName
                + " function declaration is invalid: " + detail);
    }

    private static boolean isIdentifier(String value) {
        return value.matches("[A-Za-z_][A-Za-z0-9_]*");
    }

    private static Map<String, Type> parseFields(
        String extensionName,
        String path,
        Map<?, ?> fields,
        int depth,
        boolean allowEmpty
    ) {
        if (!allowEmpty && fields.isEmpty()) {
            // An empty fields table cannot cross the transport
            // distinctly from an open table, so generated types would
            // promise an open map while validation rejected every
            // field. Omit fields for an open table instead.
            throw declarationError(extensionName,
                path + " fields must declare at least one field; omit"
                    + " fields for an open table");
        }
        Map<String, Type> parsed = new LinkedHashMap<>();
        for (Map.Entry<?, ?> field : fields.entrySet()) {
            if (!(field.getKey() instanceof String fieldName)
                    || !isIdentifier(fieldName)) {
                throw declarationError(extensionName,
                    path + " field names must be valid identifiers");
            }
            parsed.put(fieldName, parseType(
                extensionName, field.getValue(),
                path + "." + fieldName, depth + 1, null));
        }
        return parsed;
    }

    // container is null where an absent value has a representation (a
    // parameter, a table field, the return value) and names the
    // container ("array items" or "map values") where it does not, so
    // optional can be rejected there naming the function and field.
    // Depth counting mirrors normalize_spec in the Lua loader.
    private static Type parseType(
        String extensionName,
        Object value,
        String path,
        int depth,
        String container
    ) {
        if (depth > MAX_DEPTH) {
            throw declarationError(extensionName,
                path + " is nested too deeply");
        }
        if (value instanceof String name) {
            Type.Kind kind = kindOf(extensionName, path, name);
            if (kind == Type.Kind.ARRAY || kind == Type.Kind.MAP) {
                throw declarationError(extensionName,
                    path + " has unknown type " + name);
            }
            return Type.scalar(kind, false);
        }
        if (!(value instanceof Map<?, ?> map)) {
            throw declarationError(extensionName,
                path + " must be a type name or a type table");
        }
        for (Object key : map.keySet()) {
            if (!(key instanceof String option)
                    || !TYPE_OPTIONS.contains(option)) {
                throw declarationError(extensionName,
                    path + " has unknown type option " + key);
            }
        }
        if (!(map.get("type") instanceof String typeName)) {
            throw declarationError(extensionName,
                path + " has unknown type " + map.get("type"));
        }
        Type.Kind kind = kindOf(extensionName, path, typeName);
        boolean optional = false;
        if (map.containsKey("optional")) {
            if (!(map.get("optional") instanceof Boolean flag)) {
                throw declarationError(extensionName,
                    path + " optional must be a boolean");
            }
            optional = flag;
        }
        if (optional && container != null) {
            boolean arrayItems = container.equals("array items");
            throw declarationError(extensionName,
                path + " optional is not supported on " + container
                    + ": the transport has no absent "
                    + (arrayItems ? "array item" : "map value")
                    + "; declare optional on the containing "
                    + (arrayItems ? "array" : "map")
                    + " itself, or wrap each "
                    + (arrayItems ? "item" : "value")
                    + " in a table with optional fields");
        }
        String name = null;
        if (map.containsKey("name")) {
            if (kind != Type.Kind.TABLE
                    || !(map.get("name") instanceof String explicitName)
                    || !isIdentifier(explicitName)) {
                throw declarationError(extensionName,
                    path + " name must be an identifier on a table type");
            }
            name = explicitName;
        }
        Double min = null;
        Double max = null;
        if (map.containsKey("min") || map.containsKey("max")) {
            if (kind != Type.Kind.INTEGER && kind != Type.Kind.FLOAT
                    && kind != Type.Kind.NUMBER) {
                throw declarationError(extensionName,
                    path + " min and max apply to numeric types only");
            }
            min = bound(extensionName, path, map.get("min"), kind);
            max = bound(extensionName, path, map.get("max"), kind);
            if (min != null && max != null && min > max) {
                throw declarationError(extensionName,
                    path + " min must not exceed max");
            }
        }
        boolean hasFields = map.containsKey("fields");
        boolean hasItems = map.containsKey("items");
        boolean hasValues = map.containsKey("values");
        Map<String, Type> fields = Map.of();
        Type items = null;
        Type values = null;
        switch (kind) {
            case TABLE -> {
                if (hasItems || hasValues) {
                    throw declarationError(extensionName,
                        path + " table type takes fields, not items"
                            + " or values");
                }
                if (hasFields) {
                    if (!(map.get("fields") instanceof Map<?, ?> fieldMap)) {
                        throw declarationError(extensionName,
                            path + " fields must be a table of field types");
                    }
                    fields = parseFields(
                        extensionName, path, fieldMap, depth, false);
                }
            }
            case ARRAY -> {
                if (hasFields || hasValues) {
                    throw declarationError(extensionName,
                        path + " array type takes items, not fields"
                            + " or values");
                }
                if (!hasItems) {
                    throw declarationError(extensionName,
                        path + " array type requires items");
                }
                items = parseType(
                    extensionName, map.get("items"), path + "[]",
                    depth + 1, "array items");
            }
            case MAP -> {
                if (hasFields || hasItems) {
                    throw declarationError(extensionName,
                        path + " map type takes values, not fields"
                            + " or items");
                }
                if (!hasValues) {
                    throw declarationError(extensionName,
                        path + " map type requires values");
                }
                values = parseType(
                    extensionName, map.get("values"), path + "{}",
                    depth + 1, "map values");
            }
            default -> {
                if (hasFields || hasItems || hasValues) {
                    throw declarationError(extensionName,
                        path + " " + typeName
                            + " type takes no fields, items or values");
                }
            }
        }
        return new Type(kind, optional, fields, items, values, min, max, name);
    }

    private static Double bound(
        String extensionName,
        String path,
        Object value,
        Type.Kind kind
    ) {
        if (value == null) {
            return null;
        }
        if (!(value instanceof Number number)
                || !Double.isFinite(number.doubleValue())) {
            throw declarationError(extensionName,
                path + " min and max must be finite numbers");
        }
        double bound = number.doubleValue();
        if (kind == Type.Kind.INTEGER) {
            if (bound != Math.rint(bound)) {
                throw declarationError(extensionName,
                    path + " integer bounds must be whole numbers");
            }
            if (bound < Long.MIN_VALUE || bound > Long.MAX_VALUE) {
                throw declarationError(extensionName,
                    path + " integer bounds must fit the signed 64-bit"
                        + " range");
            }
        }
        return bound;
    }

    private static Type.Kind kindOf(
        String extensionName,
        String path,
        String name
    ) {
        return switch (name) {
            case "string" -> Type.Kind.STRING;
            case "integer" -> Type.Kind.INTEGER;
            case "float" -> Type.Kind.FLOAT;
            case "number" -> Type.Kind.NUMBER;
            case "boolean" -> Type.Kind.BOOLEAN;
            case "table" -> Type.Kind.TABLE;
            case "array" -> Type.Kind.ARRAY;
            case "map" -> Type.Kind.MAP;
            default -> throw declarationError(extensionName,
                path + " has unknown type " + name);
        };
    }

    /**
     * Stable fingerprint of the declared signatures, as
     * {@code sha256:<hex>}. Build-time generation embeds it in the
     * generated interface and the Runtime recomputes it from the
     * declaration captured at load, so a generated interface built
     * against a different declaration fails explicitly instead of
     * calling through a stale contract. Descriptions are excluded:
     * rewording one does not change the typed surface.
     */
    public String fingerprint() {
        StringBuilder canonical = new StringBuilder();
        List<String> names = new ArrayList<>(functions.keySet());
        names.sort(String::compareTo);
        for (String name : names) {
            Function function = functions.get(name);
            canonical.append("function ").append(name).append('\n');
            List<String> params = new ArrayList<>(function.params().keySet());
            params.sort(String::compareTo);
            for (String param : params) {
                canonical.append("param ").append(param).append(' ');
                appendType(canonical, function.params().get(param));
                canonical.append('\n');
            }
            canonical.append("returns ");
            if (function.returns() == null) {
                canonical.append("void");
            } else {
                appendType(canonical, function.returns());
            }
            canonical.append('\n');
        }
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(
                canonical.toString().getBytes(StandardCharsets.UTF_8));
            return "sha256:" + HexFormat.of().formatHex(digest);
        } catch (NoSuchAlgorithmException failure) {
            throw new AitherException(AitherErrorCode.INTERNAL_ERROR, 
                "SHA-256 is required by the Java platform", failure);
        }
    }

    private static void appendType(StringBuilder canonical, Type type) {
        canonical.append(type.kind().name().toLowerCase(java.util.Locale.ROOT));
        if (type.optional()) {
            canonical.append('?');
        }
        if (type.name() != null) {
            canonical.append(" name=").append(type.name());
        }
        if (type.min() != null) {
            canonical.append(" min=").append(type.min());
        }
        if (type.max() != null) {
            canonical.append(" max=").append(type.max());
        }
        if (!type.fields().isEmpty()) {
            canonical.append(" {");
            List<String> fields = new ArrayList<>(type.fields().keySet());
            fields.sort(String::compareTo);
            for (String field : fields) {
                canonical.append(field).append(':');
                appendType(canonical, type.fields().get(field));
                canonical.append(';');
            }
            canonical.append('}');
        }
        if (type.items() != null) {
            canonical.append(" [");
            appendType(canonical, type.items());
            canonical.append(']');
        }
        if (type.values() != null) {
            canonical.append(" <");
            appendType(canonical, type.values());
            canonical.append('>');
        }
    }

    /** Declared function names in declaration order. */
    public List<String> functionNames() {
        return List.copyOf(functions.keySet());
    }
}
