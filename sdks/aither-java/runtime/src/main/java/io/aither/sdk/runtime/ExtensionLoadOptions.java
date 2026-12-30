package io.aither.sdk.runtime;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;

/** Immutable options for discovering and starting Lua extensions. */
public final class ExtensionLoadOptions {
    private final List<ExtensionSource> sources;
    private final List<String> enabled;
    private final Map<String, Map<String, Object>> config;
    private final List<ExtensionSource.Type> sourcePrecedence;
    private final boolean selectionSpecified;

    private ExtensionLoadOptions(
        List<ExtensionSource> sources,
        List<String> enabled,
        Map<String, Map<String, Object>> config,
        List<ExtensionSource.Type> sourcePrecedence,
        boolean selectionSpecified
    ) {
        this.sources = List.copyOf(sources);
        this.enabled = List.copyOf(enabled);
        this.config = copyConfig(config);
        this.sourcePrecedence = sourcePrecedence == null
            ? null
            : List.copyOf(sourcePrecedence);
        this.selectionSpecified = selectionSpecified;
    }

    /** Starts building extension loading options. */
    public static Builder builder() {
        return new Builder();
    }

    Map<String, Object> toLuaOptions() {
        Map<String, Object> options = new LinkedHashMap<>();
        List<Map<String, Object>> sourceOptions = new ArrayList<>(sources.size());
        for (ExtensionSource source : sources) {
            sourceOptions.add(source.toLuaOptions());
        }
        options.put("sources", sourceOptions);
        if (selectionSpecified) {
            options.put("enabled", enabled);
        }
        if (!config.isEmpty()) {
            options.put("config", config);
        }
        if (sourcePrecedence != null) {
            List<String> precedence = new ArrayList<>(sourcePrecedence.size());
            for (ExtensionSource.Type type : sourcePrecedence) {
                precedence.add(type.luaName());
            }
            options.put("source_precedence", precedence);
        }
        return options;
    }

    private static Map<String, Map<String, Object>> copyConfig(
        Map<String, Map<String, Object>> config
    ) {
        Map<String, Map<String, Object>> copy = new LinkedHashMap<>();
        config.forEach((name, values) -> copy.put(
            name,
            new LinkedHashMap<>(values)
        ));
        return copy;
    }

    private static void requireExtensionName(String name) {
        Objects.requireNonNull(name, "name");
        if (!name.matches("[A-Za-z0-9][A-Za-z0-9._-]*")) {
            throw new IllegalArgumentException("Invalid extension name: " + name);
        }
    }

    /** Fluent builder for {@link ExtensionLoadOptions}. */
    public static final class Builder {
        private final List<ExtensionSource> sources = new ArrayList<>();
        private final List<String> enabled = new ArrayList<>();
        private final Map<String, Map<String, Object>> config = new LinkedHashMap<>();
        private List<ExtensionSource.Type> sourcePrecedence;
        private boolean selectionSpecified;

        private Builder() {}

        /** Adds an extension source. */
        public Builder source(ExtensionSource source) {
            sources.add(Objects.requireNonNull(source, "source"));
            return this;
        }

        /** Adds a local directory source. */
        public Builder localDirectory(Path directory) {
            return source(ExtensionSource.local(directory));
        }

        /** Adds a LuaRocks tree source; use {@link #enable(String)} to select rocks. */
        public Builder luaRocksTree(Path tree) {
            return source(ExtensionSource.luaRocks(tree));
        }

        /** Adds a LuaRocks tree source with a custom module namespace. */
        public Builder luaRocksTree(Path tree, String namespace) {
            return source(ExtensionSource.luaRocks(tree, namespace));
        }

        /** Adds a LuaRocks source that explicitly loads all its discovered extensions. */
        public Builder allLuaRocksExtensions(Path tree) {
            return source(ExtensionSource.luaRocksAll(tree));
        }

        /** Adds a LuaRocks source that loads all extensions in a custom namespace. */
        public Builder allLuaRocksExtensions(Path tree, String namespace) {
            return source(ExtensionSource.luaRocksAll(tree, namespace));
        }

        /** Selects a discovered extension by its manifest name. */
        public Builder enable(String name) {
            requireExtensionName(name);
            if (enabled.contains(name)) {
                throw new IllegalArgumentException("Extension is already enabled: " + name);
            }
            selectionSpecified = true;
            enabled.add(name);
            return this;
        }

        /** Selects multiple discovered extensions by their manifest names. */
        public Builder enabled(String... names) {
            Objects.requireNonNull(names, "names");
            selectionSpecified = true;
            for (String name : names) {
                enable(name);
            }
            return this;
        }

        /** Sets one value in an extension's configuration table. */
        public Builder configure(String extensionName, String key, Object value) {
            requireExtensionName(extensionName);
            Objects.requireNonNull(key, "key");
            Objects.requireNonNull(value, "value");
            if (key.isBlank()) {
                throw new IllegalArgumentException("Extension configuration key must not be blank");
            }
            Map<String, Object> extensionConfig = config.computeIfAbsent(
                extensionName,
                ignored -> new LinkedHashMap<>()
            );
            if (extensionConfig.putIfAbsent(key, value) != null) {
                throw new IllegalArgumentException(
                    "Extension configuration is already set: "
                        + extensionName
                        + "."
                        + key
                );
            }
            return this;
        }

        /** Sets source precedence; sources omitted here have the lowest precedence. */
        public Builder sourcePrecedence(ExtensionSource.Type... types) {
            Objects.requireNonNull(types, "types");
            if (types.length == 0) {
                throw new IllegalArgumentException("Source precedence must not be empty");
            }
            List<ExtensionSource.Type> precedence = new ArrayList<>(types.length);
            for (ExtensionSource.Type type : types) {
                Objects.requireNonNull(type, "type");
                if (precedence.contains(type)) {
                    throw new IllegalArgumentException(
                        "Source precedence must not contain duplicates: " + type
                    );
                }
                precedence.add(type);
            }
            sourcePrecedence = List.copyOf(precedence);
            return this;
        }

        /** Validates and creates immutable extension loading options. */
        public ExtensionLoadOptions build() {
            if (sources.isEmpty()) {
                throw new AitherException(
                    AitherErrorCode.EXTENSION_ERROR, "At least one extension source is required");
            }
            boolean requiresExplicitSelection = sources.stream().anyMatch(
                source -> source.type() == ExtensionSource.Type.LUAROCKS
                    && !source.loadsAll()
            );
            if (requiresExplicitSelection && !selectionSpecified) {
                throw new AitherException(AitherErrorCode.EXTENSION_ERROR, 
                    "LuaRocks sources require enabled extensions or allLuaRocksExtensions"
                );
            }
            return new ExtensionLoadOptions(
                sources,
                enabled,
                config,
                sourcePrecedence,
                selectionSpecified
            );
        }
    }
}
