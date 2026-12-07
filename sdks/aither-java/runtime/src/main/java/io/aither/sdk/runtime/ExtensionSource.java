package io.aither.sdk.runtime;

import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/** A filesystem source from which the Runtime can discover Lua extensions. */
public final class ExtensionSource {
    public enum Type {
        LOCAL("local"),
        LUAROCKS("luarocks");

        private final String luaName;

        Type(String luaName) {
            this.luaName = luaName;
        }

        String luaName() {
            return luaName;
        }
    }

    private final Type type;
    private final String path;
    private final String namespace;
    private final boolean loadAll;

    private ExtensionSource(Type type, Path path, String namespace, boolean loadAll) {
        this.type = type;
        this.path = requirePath(path);
        this.namespace = namespace;
        this.loadAll = loadAll;
    }

    /** Creates a source that discovers extensions in child directories. */
    public static ExtensionSource local(Path directory) {
        return new ExtensionSource(Type.LOCAL, directory, null, false);
    }

    /** Creates a LuaRocks tree source using the default Aither namespace. */
    public static ExtensionSource luaRocks(Path tree) {
        return luaRocks(tree, null);
    }

    /** Creates a LuaRocks tree source with a custom module namespace. */
    public static ExtensionSource luaRocks(Path tree, String namespace) {
        return new ExtensionSource(Type.LUAROCKS, tree, requireNamespace(namespace), false);
    }

    /** Creates a LuaRocks source that explicitly enables every discovered extension. */
    public static ExtensionSource luaRocksAll(Path tree) {
        return luaRocksAll(tree, null);
    }

    /** Creates a LuaRocks source that explicitly enables every extension in a namespace. */
    public static ExtensionSource luaRocksAll(Path tree, String namespace) {
        return new ExtensionSource(Type.LUAROCKS, tree, requireNamespace(namespace), true);
    }

    Type type() {
        return type;
    }

    boolean loadsAll() {
        return loadAll;
    }

    Map<String, Object> toLuaOptions() {
        Map<String, Object> options = new LinkedHashMap<>();
        options.put("type", type.luaName());
        if (type == Type.LOCAL) {
            options.put("path", path);
        } else {
            options.put("tree", path);
            if (namespace != null) {
                options.put("namespace", namespace);
            }
            if (loadAll) {
                options.put("load_all", true);
            }
        }
        return options;
    }

    private static String requirePath(Path path) {
        Objects.requireNonNull(path, "path");
        String value = path.toString();
        if (value.isBlank()) {
            throw new IllegalArgumentException("Extension source path must not be blank");
        }
        return value;
    }

    private static String requireNamespace(String namespace) {
        if (namespace != null && namespace.isBlank()) {
            throw new IllegalArgumentException("LuaRocks namespace must not be blank");
        }
        return namespace;
    }
}
