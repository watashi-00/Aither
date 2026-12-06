# Aither Extensions

Aither Extensions are trusted Lua packages that can be loaded into a running
Runtime. The package is a directory on the host filesystem. After an Aither
release includes the generic extension loader, adding an extension does not
require recompiling the C Shim or SDK.

## Package layout and manifest

```text
my-application/
└── extensions/
    ├── com-acme-greeting/
    │   ├── manifest.lua
    │   └── init.lua
    └── com-acme-search/
        ├── manifest.lua
        └── init.lua
```

Each extension is a separate directory with its own `manifest.lua`. The
manifest identifies the extension and names its Lua entrypoint:

```lua
return {
    -- Unique identifier for this extension in the Runtime.
    name = "com.acme.greeting",
    version = "1.0.0",
    aither_api = 1,
    -- Path relative to this manifest.lua file.
    entrypoint = "init.lua"
}
```

The entrypoint returns an initializer and named operations:

```lua
return {
    initialize = function(runtime, config)
        local prefix = config.prefix or ""
        return {
            -- Each operation receives an arguments table.
            greet = function(arguments)
                return {
                    message = prefix .. arguments.name
                }
            end
        }
    end,
}
```

The initializer receives the Runtime and extension configuration. It must
return a table whose values are functions. Each operation receives one table
of arguments, making the same contract usable from Lua, C, and Java hosts.

## Accessing the Runtime and Lua utilities

The `runtime` passed to `initialize(runtime, config)` is the same Runtime
managed by the host, not a separate or reduced instance. An extension can keep
that reference in its operation closures and call public Runtime methods while
the Runtime is running, such as `status`, `chat`, `embed`, and the Agent
lifecycle methods. Operations do not need a Runtime argument on every call.
The [echo extension](../examples/extensions/echo/init.lua) demonstrates this
by reading the Runtime status from an operation.

The loader also adds the extension directory to Lua's `package.path` and
preserves the host's existing search paths. This lets extensions use
`require` for their own files and Lua modules available in the Aither Runtime.
The Java SDK and the C host configure the bundled Runtime paths automatically.
Although internal Aither Lua modules may be importable, only APIs documented
for extensions should be treated as stable; internal module paths may change.

## Loading one extension

`load_extension` takes the path to the extension's `manifest.lua` file, not
just its containing directory. Load it after starting the Runtime:

```lua
runtime:start()
-- O argumento aponta para o arquivo manifest.lua.
runtime:load_extension(
    "/path/to/my-application/extensions/com-acme-greeting/manifest.lua",
    { prefix = "Hello, " }
)

local result = runtime:invoke_extension(
    "com.acme.greeting",
    "greet",
    { name = "Ada" }
)
```

The manifest and its entrypoint must be readable by the host process. Aither
adds the manifest's directory to Lua's package search path so the extension can
`require` its own Lua files. Use unique package names for extension-internal
dependencies.

## Loading multiple extensions

`load_extensions` discovers extensions in the immediate child directories of
a root directory. With no argument, the root defaults to `extensions` relative
to the host process's current working directory (normally the project root).
An explicit path can be used when the host keeps extensions elsewhere:

```lua
local loaded = runtime:load_extensions()
-- Alternatively: runtime:load_extensions("/opt/my-application/extensions")
```

Every child directory containing a `manifest.lua` is loaded in path-sorted
order. The method returns an array of metadata tables (`name`, `version`, and
`state`). Each extension receives an empty configuration when loaded this way;
use `load_extension(manifestPath, config)` when an extension needs custom
configuration. Directories without a manifest are ignored. Discovery is not
recursive.

The root defaults to the host process's current working directory plus
`extensions`; it is not inferred from the location of the SDK binary. If the
default directory does not exist, the result is an empty array. A missing
explicit root is an error.

## Using the binary SDK

The binary SDK embeds the Lua interpreter and Aither Runtime; extension source
files remain separate and are loaded at runtime. A Java host can use the
existing generic `invoke` API:

```java
import java.util.List;
import java.util.Map;

List<?> loaded = (List<?>) runtime.invoke("load_extensions");

Object result = runtime.invoke(
    "invoke_extension",
    "com.acme.greeting",
    "greet",
    Map.of("name", "Ada")
);
```

The default root is relative to the host process's current working directory.
For a non-default root, pass its path to `load_extensions`. To load one
extension with custom configuration, call `load_extension` with its manifest
path instead of also calling `load_extensions` for the same extension.
No Aither repository checkout or per-extension native build is needed.
Applications that store extension files inside a JAR or another archive must
extract them to a real directory first; automatic archive extraction is not
part of this version.

The manifest's `aither_api` must match the supported extension API version. An
extension name can only be loaded once per Runtime. On `Runtime.stop()`, Aither
calls each loaded extension's optional `shutdown(instance, runtime)` hook in
reverse load order and reports shutdown failures.

## Scope and trust

The initial extension API supports Lua packages with a manifest, initializer,
operations, and optional shutdown hook. It does not include a package manager,
dependency version resolver, native extensions, unloading, or hot reload.
Extensions expose named operations through the generic extension API;
automatic registration as a chat/embedding provider, tool, or storage backend
is not part of this first version.

Storage adapters can still be packaged as trusted Lua modules alongside an
extension and selected explicitly through host provider configuration. See
the [persistence guide](persistence.md); the generic loader does not discover
or register those adapters automatically.

Extensions execute as trusted Lua code in the Runtime's Lua state, with access to
the libraries available to that process. The initial loader does not sandbox
extensions or enforce declared capabilities. Only load extensions whose code you
trust. For calls from C or Java, arguments and results should use the Shim's
supported value types: null, booleans, finite numbers, UTF-8 strings, dense
arrays, and string-keyed objects.
