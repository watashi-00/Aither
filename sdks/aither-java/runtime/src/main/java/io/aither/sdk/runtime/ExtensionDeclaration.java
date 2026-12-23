package io.aither.sdk.runtime;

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
                    params.put(
                        String.valueOf(param.getKey()),
                        parseType(param.getValue()));
                }
            }
            Type returns = function.containsKey("returns")
                ? parseType(function.get("returns"))
                : null;
            parsed.put(name, new Function(name, description, params, returns));
        }
        return new ExtensionDeclaration(parsed);
    }

    private static Type parseType(Object value) {
        if (value instanceof String name) {
            return Type.scalar(kindOf(name), false);
        }
        if (!(value instanceof Map<?, ?> map)) {
            throw new IllegalArgumentException(
                "Extension declared type must be a name or a table");
        }
        Type.Kind kind = kindOf(String.valueOf(map.get("type")));
        boolean optional = Boolean.TRUE.equals(map.get("optional"));
        Map<String, Type> fields = new LinkedHashMap<>();
        if (map.get("fields") instanceof Map<?, ?> fieldMap) {
            for (Map.Entry<?, ?> field : fieldMap.entrySet()) {
                fields.put(
                    String.valueOf(field.getKey()),
                    parseType(field.getValue()));
            }
        }
        Type items = map.containsKey("items")
            ? parseType(map.get("items"))
            : null;
        Type values = map.containsKey("values")
            ? parseType(map.get("values"))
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

    /** Declared function names in declaration order. */
    public List<String> functionNames() {
        return List.copyOf(functions.keySet());
    }
}
