package io.aither.sdk.runtime;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;

/**
 * Generates Java source for a typed extension interface from the
 * extension's Lua function declaration.
 *
 * <p>The extension developer only writes the declaration. Generating
 * the interface is automatic and happens at build time, before the
 * host application compiles: the build reads the declaration document
 * of a static extension dependency, generates this source into the
 * build's generated-sources, and it compiles with the rest of the
 * project. At runtime
 * {@link AitherRuntime#loadExtension(Class)} loads the
 * extension and returns the typed handle ready, validating that the
 * loaded declaration matches the one this interface was generated
 * from. Declared
 * tables become records, arrays become lists and maps become maps, so
 * no extension call returns {@code Object} or an untyped map for a
 * declared function.
 *
 * <p>Generated names stay short and predictable: params and result
 * records are the function name plus {@code Params} or {@code Result},
 * and a nested table record is named after its field alone, never by
 * stacking the declaration path. A table declaration may carry an
 * explicit {@code name} to override the field name. Two declarations
 * generating the same type name fail generation, naming both.
 */
public final class ExtensionCodegen {

    // Java keywords and literals cannot name a generated method or
    // record component. A Lua declaration may use them as function or
    // field names, so generation rejects them naming the declaration
    // instead of emitting source that does not compile.
    private static final Set<String> JAVA_RESERVED =
        Set.of(
            "abstract", "assert", "boolean", "break", "byte", "case",
            "catch", "char", "class", "const", "continue", "default",
            "do", "double", "else", "enum", "extends", "false",
            "final", "finally", "float", "for", "goto", "if",
            "implements", "import", "instanceof", "int", "interface",
            "long", "native", "new", "null", "package", "private",
            "protected", "public", "return", "short", "static",
            "strictfp", "super", "switch", "synchronized", "this",
            "throw", "throws", "transient", "true", "try", "void",
            "volatile", "while", "_");

    private ExtensionCodegen() {}

    /**
     * Generates the Java source of one typed extension interface.
     *
     * @param extensionName declared extension name, used in the header
     * @param declaration declaration read from the load metadata
     * @param packageName package of the generated interface
     * @param interfaceName simple name of the generated interface
     * @return complete Java source file content
     */
    /**
     * Generates the Java source of one typed extension interface,
     * embedding the extension identity the interface was generated
     * from. The Runtime validates those constants against the loaded
     * extension, so a stale generated interface fails at load naming
     * the divergence instead of calling through an old contract.
     *
     * @param extensionName declared extension name
     * @param extensionVersion extension version from the manifest, or
     *     null when the caller only has a declaration
     * @param compatibility declared compatibility level, or a
     *     negative value when unknown
     * @param declaration declaration from the declaration document
     * @param packageName package of the generated interface
     * @param interfaceName simple name of the generated interface
     * @return complete Java source file content
     */
    public static String javaSource(
        String extensionName,
        String extensionVersion,
        int compatibility,
        ExtensionDeclaration declaration,
        String packageName,
        String interfaceName
    ) {
        return generate(
            extensionName, extensionVersion, compatibility,
            declaration, packageName, interfaceName, null);
    }

    /**
     * Generates the Java source of one typed extension interface,
     * embedding the extension identity and the conventional manifest
     * path it was generated from, so
     * {@link AitherRuntime#loadExtension(Class)} needs no second path
     * declaration at the load site.
     *
     * @param manifestPath conventional manifest path resolved at
     *     build time, or null when the caller has none
     */
    public static String javaSource(
        String extensionName,
        String extensionVersion,
        int compatibility,
        ExtensionDeclaration declaration,
        String packageName,
        String interfaceName,
        String manifestPath
    ) {
        return generate(
            extensionName, extensionVersion, compatibility,
            declaration, packageName, interfaceName, manifestPath);
    }

    public static String javaSource(
        String extensionName,
        ExtensionDeclaration declaration,
        String packageName,
        String interfaceName
    ) {
        return generate(
            extensionName, null, -1, declaration, packageName, interfaceName,
            null);
    }

    private static String generate(
        String extensionName,
        String extensionVersion,
        int compatibility,
        ExtensionDeclaration declaration,
        String packageName,
        String interfaceName,
        String manifestPath
    ) {
        Objects.requireNonNull(extensionName, "extensionName");
        Objects.requireNonNull(declaration, "declaration");
        Objects.requireNonNull(packageName, "packageName");
        Objects.requireNonNull(interfaceName, "interfaceName");
        validatePackageName(packageName);

        List<String> records = new ArrayList<>();
        Map<String, String> generatedNames = new LinkedHashMap<>();
        registerName(interfaceName, "the interface name", generatedNames);
        Map<String, String> methodNames = new LinkedHashMap<>();
        List<String> methods = new ArrayList<>();
        List<String> names = new ArrayList<>(declaration.functions().keySet());
        names.sort(String::compareTo);
        for (String name : names) {
            ExtensionDeclaration.Function function =
                declaration.functions().get(name);
            String base = pascalCase(name);
            String paramsType = null;
            if (!function.params().isEmpty()) {
                paramsType = base + "Params";
                records.add(recordSource(
                    paramsType,
                    function.params(),
                    records,
                    generatedNames,
                    name + ".params"));
            }
            String returnType = "void";
            if (function.returns() != null) {
                returnType = javaType(
                    function.returns(),
                    base + "Result",
                    name + ".returns",
                    records,
                    generatedNames);
            }
            String methodName = camelCase(name);
            validateMemberName(methodName, name);
            String previousMethod = methodNames.putIfAbsent(methodName, name);
            if (previousMethod != null) {
                throw new IllegalArgumentException(
                    "Generated method name " + methodName + " collides: "
                        + "declared by functions " + previousMethod
                        + " and " + name
                        + "; rename one function in the declaration");
            }
            StringBuilder method = new StringBuilder();
            if (function.description() != null) {
                method.append("    /** ")
                    .append(escapeJavadoc(function.description()))
                    .append(" */\n");
            }
            method.append("    ")
                .append(returnType)
                .append(' ')
                .append(methodName)
                .append('(');
            if (paramsType != null) {
                method.append(paramsType).append(" params");
            }
            method.append(");");
            methods.add(method.toString());
        }

        StringBuilder source = new StringBuilder();
        source.append("package ").append(packageName).append(";\n\n");
        source.append("import java.util.List;\n");
        source.append("import java.util.Map;\n\n");
        source.append("/**\n");
        source.append(" * Typed interface for extension ")
            .append(escapeJavadoc(extensionName)).append(".\n");
        source.append(" * Generated by Aither from the extension function"
            + " declaration. Do not edit.\n");
        source.append(" */\n");
        source.append("public interface ").append(interfaceName)
            .append(" {\n\n");
        source.append("    /** Declared extension name. */\n");
        source.append("    String EXTENSION_NAME = ")
            .append(stringLiteral(extensionName)).append(";\n\n");
        if (extensionVersion != null) {
            source.append("    /** Extension version this interface was"
                + " generated from. */\n");
            source.append("    String EXTENSION_VERSION = ")
                .append(stringLiteral(extensionVersion)).append(";\n\n");
        }
        if (compatibility >= 0) {
            source.append("    /** Compatibility level this interface was"
                + " generated from. */\n");
            source.append("    int EXTENSION_COMPATIBILITY = ")
                .append(compatibility).append(";\n\n");
        }
        if (manifestPath != null) {
            source.append("    /** Conventional manifest path this"
                + " interface was generated from; the single"
                + " declaration loadExtension(Class) loads by. */\n");
            source.append("    String EXTENSION_MANIFEST_PATH = ")
                .append(stringLiteral(manifestPath)).append(";\n\n");
        }
        source.append("    /** Fingerprint of the declared signatures"
            + " this interface was generated from. */\n");
        source.append("    String DECLARATION_FINGERPRINT = ")
            .append(stringLiteral(declaration.fingerprint()))
            .append(";\n\n");
        for (String method : methods) {
            source.append(method).append("\n\n");
        }
        for (String record : records) {
            source.append(record).append("\n\n");
        }
        source.append("}\n");
        return source.toString();
    }

    private static String recordSource(
        String recordName,
        Map<String, ExtensionDeclaration.Type> fields,
        List<String> records,
        Map<String, String> generatedNames,
        String origin
    ) {
        registerName(recordName, origin, generatedNames);
        List<String> fieldNames = new ArrayList<>(fields.keySet());
        fieldNames.sort(String::compareTo);
        StringBuilder record = new StringBuilder();
        record.append("    record ").append(recordName).append('(');
        List<String> components = new ArrayList<>();
        Map<String, String> componentNames = new LinkedHashMap<>();
        for (String field : fieldNames) {
            ExtensionDeclaration.Type type = fields.get(field);
            String componentName = camelCase(field);
            validateMemberName(componentName, origin + "." + field);
            String previousField =
                componentNames.putIfAbsent(componentName, field);
            if (previousField != null) {
                throw new IllegalArgumentException(
                    "Generated component name " + componentName
                        + " collides in " + recordName + ": declared by "
                        + "fields " + previousField + " and " + field
                        + " at " + origin
                        + "; rename one field in the declaration");
            }
            components.add(
                javaType(
                    type,
                    pascalCase(field),
                    origin + "." + field,
                    records,
                    generatedNames)
                    + " " + componentName);
        }
        record.append(String.join(", ", components)).append(") {}");
        return record.toString();
    }

    private static void registerName(
        String recordName,
        String origin,
        Map<String, String> generatedNames
    ) {
        if (!recordName.matches("[A-Za-z_][A-Za-z0-9_]*")
            || JAVA_RESERVED.contains(recordName)) {
            throw new IllegalArgumentException(
                "Generated type name is not a valid identifier: "
                    + recordName + " declared at " + origin);
        }
        String previous = generatedNames.putIfAbsent(recordName, origin);
        if (previous != null) {
            throw new IllegalArgumentException(
                "Generated type name " + recordName + " collides: declared at "
                    + previous + " and " + origin
                    + "; rename one with an explicit name in the declaration");
        }
    }

    private static void validateMemberName(String memberName, String origin) {
        if (!memberName.matches("[A-Za-z_$][A-Za-z0-9_$]*")
            || JAVA_RESERVED.contains(memberName)) {
            throw new IllegalArgumentException(
                "Generated member name is not a valid Java identifier: "
                    + memberName + " declared at " + origin
                    + "; rename it in the declaration");
        }
    }

    private static void validatePackageName(String packageName) {
        for (String segment : packageName.split("\\.", -1)) {
            if (!segment.matches("[A-Za-z_$][A-Za-z0-9_$]*")
                || JAVA_RESERVED.contains(segment)) {
                throw new IllegalArgumentException(
                    "Generated package name is not valid: " + packageName);
            }
        }
    }

    private static String javaType(
        ExtensionDeclaration.Type type,
        String suggestedName,
        String origin,
        List<String> records,
        Map<String, String> generatedNames
    ) {
        return switch (type.kind()) {
            case STRING -> "String";
            case INTEGER -> type.fitsInt()
                ? (type.optional() ? "Integer" : "int")
                : (type.optional() ? "Long" : "long");
            case FLOAT, NUMBER -> type.optional() ? "Double" : "double";
            case BOOLEAN -> type.optional() ? "Boolean" : "boolean";
            case TABLE -> {
                if (type.fields().isEmpty()) {
                    yield "Map<String, Object>";
                }
                String recordName =
                    type.name() != null ? type.name() : suggestedName;
                records.add(recordSource(
                    recordName, type.fields(), records, generatedNames, origin));
                yield recordName;
            }
            case ARRAY -> "List<" + boxedType(
                type.items(), suggestedName, origin + "[]",
                records, generatedNames) + ">";
            case MAP -> "Map<String, " + boxedType(
                type.values(), suggestedName, origin + "{}",
                records, generatedNames) + ">";
        };
    }

    private static String boxedType(
        ExtensionDeclaration.Type type,
        String suggestedName,
        String origin,
        List<String> records,
        Map<String, String> generatedNames
    ) {
        String java = javaType(
            type, suggestedName, origin, records, generatedNames);
        return switch (java) {
            case "double" -> "Double";
            case "boolean" -> "Boolean";
            case "int" -> "Integer";
            case "long" -> "Long";
            default -> java;
        };
    }

    static String camelCase(String name) {
        StringBuilder result = new StringBuilder();
        boolean upper = false;
        for (char character : name.toCharArray()) {
            if (character == '_' || character == '-') {
                upper = result.length() > 0;
            } else if (upper) {
                result.append(Character.toUpperCase(character));
                upper = false;
            } else {
                result.append(character);
            }
        }
        return result.toString();
    }

    static String pascalCase(String name) {
        String camel = camelCase(name);
        if (camel.isEmpty()) {
            return camel;
        }
        return Character.toUpperCase(camel.charAt(0)) + camel.substring(1);
    }

    private static String stringLiteral(String text) {
        StringBuilder literal = new StringBuilder("\"");
        for (char character : text.toCharArray()) {
            switch (character) {
                case '\\' -> literal.append("\\\\");
                case '"' -> literal.append("\\\"");
                case '\n' -> literal.append("\\n");
                case '\r' -> literal.append("\\r");
                case '\t' -> literal.append("\\t");
                default -> {
                    if (character < 0x20 || character == 0x7F) {
                        literal.append(String.format(
                            "\\u%04x", (int) character));
                    } else {
                        literal.append(character);
                    }
                }
            }
        }
        return literal.append('"').toString();
    }

    private static String escapeJavadoc(String text) {
        StringBuilder escaped = new StringBuilder();
        for (char character : text.toCharArray()) {
            if (character == '\n' || character == '\r'
                    || character < 0x20 || character == 0x7F) {
                escaped.append(' ');
            } else {
                escaped.append(character);
            }
        }
        return escaped.toString().replace("*/", "* /");
    }

    /** Field order used by generated records: alphabetical. */
    static List<String> sortedFields(Map<String, ?> fields) {
        List<String> names = new ArrayList<>(fields.keySet());
        names.sort(String::compareTo);
        return names;
    }

    /** Declaration fields keyed by generated component name. */
    static Map<String, String> componentFields(
        Map<String, ExtensionDeclaration.Type> fields
    ) {
        Map<String, String> byComponent = new LinkedHashMap<>();
        for (String field : fields.keySet()) {
            byComponent.put(camelCase(field), field);
        }
        return byComponent;
    }
}
