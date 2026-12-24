package io.aither.sdk.runtime;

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
        Map<String, Function> parsed = new LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : functionMap.entrySet()) {
            String name = String.valueOf(entry.getKey());
            if (!(entry.getValue() instanceof Map<?, ?> function)) {
                throw new IllegalArgumentException(
                    "Extension function declaration for " + name
                        + " must be a table");
            }
            String description = function.get("description") instanceof String text
                ? text
                : null;
            Map<String, Type> params = new LinkedHashMap<>();
            if (function.get("params") instanceof Map<?, ?> paramMap) {
                for (Map.Entry<?, ?> param : paramMap.entrySet()) {
                    String field = String.valueOf(param.getKey());
                    params.put(
                        field,
                        parseType(
                            param.getValue(),
                            name + ".params." + field,
                            null));
                }
            }
            Type returns = function.containsKey("returns")
                ? parseType(function.get("returns"), name + ".returns", null)
                : null;
            parsed.put(name, new Function(name, description, params, returns));
        }
        return new ExtensionDeclaration(parsed);
    }

    // container is null where an absent value has a representation (a
    // parameter, a table field, the return value) and names the
    // container ("array items" or "map values") where it does not, so
    // optional can be rejected there naming the function and field.
    private static Type parseType(Object value, String path, String container) {
        if (value instanceof String name) {
            return Type.scalar(kindOf(name), false);
        }
        if (!(value instanceof Map<?, ?> map)) {
            throw new IllegalArgumentException(
                "Extension declared type must be a name or a table");
        }
        Type.Kind kind = kindOf(String.valueOf(map.get("type")));
        boolean optional = Boolean.TRUE.equals(map.get("optional"));
        if (optional && container != null) {
            boolean arrayItems = container.equals("array items");
            throw new IllegalArgumentException(
                "Extension function declaration is invalid: " + path
                    + " optional is not supported on " + container
                    + ": the transport has no absent "
                    + (arrayItems ? "array item" : "map value")
                    + "; declare optional on the containing "
                    + (arrayItems ? "array" : "map")
                    + " itself, or wrap each "
                    + (arrayItems ? "item" : "value")
                    + " in a table with optional fields");
        }
        Map<String, Type> fields = new LinkedHashMap<>();
        if (map.get("fields") instanceof Map<?, ?> fieldMap) {
            for (Map.Entry<?, ?> field : fieldMap.entrySet()) {
                String fieldName = String.valueOf(field.getKey());
                fields.put(
                    fieldName,
                    parseType(
                        field.getValue(), path + "." + fieldName, null));
            }
        }
        Type items = map.containsKey("items")
            ? parseType(map.get("items"), path + "[]", "array items")
            : null;
        Type values = map.containsKey("values")
            ? parseType(map.get("values"), path + "{}", "map values")
            : null;
        Double min = map.get("min") instanceof Number bound
            ? bound.doubleValue()
            : null;
        Double max = map.get("max") instanceof Number bound
            ? bound.doubleValue()
            : null;
        String name = map.get("name") instanceof String text ? text : null;
        return new Type(kind, optional, fields, items, values, min, max, name);
    }

    private static Type.Kind kindOf(String name) {
        return switch (name) {
            case "string" -> Type.Kind.STRING;
            case "integer" -> Type.Kind.INTEGER;
            case "float" -> Type.Kind.FLOAT;
            case "number" -> Type.Kind.NUMBER;
            case "boolean" -> Type.Kind.BOOLEAN;
            case "table" -> Type.Kind.TABLE;
            case "array" -> Type.Kind.ARRAY;
            case "map" -> Type.Kind.MAP;
            default -> throw new IllegalArgumentException(
                "Unknown extension declared type: " + name);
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
            throw new IllegalStateException(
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
