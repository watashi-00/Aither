# Aither Extensions

Aither Extensions are trusted Lua packages that can be loaded into a running
Runtime. The package is a directory on the host filesystem. After an Aither
release includes the generic extension loader, adding an extension does not
require recompiling the C Shim or SDK.

## Package layout

```text
my-extension/
├── manifest.lua
├── init.lua
└── aither_example_extension/
    └── helper.lua
```

`manifest.lua` returns the extension metadata:

```lua
return {
    name = "com.example.my-extension",
    version = "1.0.0",
    aither_api = 1,
    entrypoint = "init.lua"
}
```

The entrypoint returns an initializer and a table of named operations:

```lua
local helper = require("aither_example_extension.helper")

return {
    initialize = function(runtime, config)
        local prefix = config.prefix or ""
        return {
            decorate = function(arguments)
                return {
                    text = helper(prefix, arguments.text)
                }
            end
        }
    end,
    shutdown = function(instance, runtime)
        -- Release resources created by initialize.
    end
}
```

The initializer receives the Runtime and extension configuration. It must return
a table whose values are functions. Each operation receives one table of
arguments, making the same contract usable from Lua, C, and Java hosts.

## Loading and calling an extension

Load extensions after starting the Runtime:

```lua
runtime:start()
runtime:load_extension("/path/to/my-extension", { prefix = "Aither: " })

local result = runtime:invoke_extension(
    "com.example.my-extension",
    "decorate",
    { text = "hello" }
)
```

The extension path must be readable by the host process. Aither adds that
directory to Lua's package search path so the extension can `require` its own
Lua files. Use unique package names for extension-internal dependencies.

An application that uses only the binary SDK can keep its extension alongside
the application and pass its filesystem path through the SDK's generic
invocation API. No Aither repository checkout or per-extension native build is
needed. For example, a Java application can use:

```java
String extensionPath = "/path/to/my-extension";
runtime.invoke("load_extension", extensionPath, Map.of("prefix", "Aither: "));
Object result = runtime.invoke(
    "invoke_extension",
    "com.example.my-extension",
    "decorate",
    Map.of("text", "hello")
);
```

The binary SDK embeds the Lua interpreter and Aither Runtime; extension source
files remain separate and are loaded at runtime. The current loader requires a
real directory on disk. If the application stores an extension inside a JAR or
another archive, the application must extract it to a directory before
loading; automatic archive extraction is not part of this version.

The manifest's `aither_api` must match the supported extension API version. An
extension name can only be loaded once per Runtime. On `Runtime.stop()`, Aither
calls each loaded extension's optional `shutdown(instance, runtime)` hook in
reverse load order and reports shutdown failures.

## Scope and trust

The initial extension API supports Lua packages with an explicit directory,
manifest, initializer, operations, and optional shutdown hook. It does not
include a package manager, dependency version resolver, native extensions,
unloading, or hot reload. Extensions expose named operations through the generic
extension API; automatic registration as a chat/embedding provider, tool, or
storage backend is not part of this first version.

Extensions execute as trusted Lua code in the Runtime's Lua state, with access to
the libraries available to that process. The initial loader does not sandbox
extensions or enforce declared capabilities. Only load extensions whose code you
trust. For calls from C or Java, arguments and results should use the Shim's
supported value types: null, booleans, finite numbers, UTF-8 strings, dense
arrays, and string-keyed objects.
