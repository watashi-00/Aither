# Aither Extensions

Aither Extensions are trusted Lua packages that can be loaded into a Runtime.
The package is a directory on the host filesystem. After an Aither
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
    -- The extension's own version.
    version = "1.0.0",
    -- The Aither version this extension targets.
    aither_version = "0.7.0",
    -- The extension compatibility level this extension targets.
    compatibility = 1,
    -- Module name relative to the extension package.
    entrypoint = "init"
}
```

A manifest declares three versions. `version` is the extension's own
version. `aither_version` records the Aither version the extension was built
and tested against; it is informational and does not gate loading, so an
extension targeting an older Aither release still loads on a newer one.
`compatibility` is an integer compatibility level and is the value that
gates loading. The current Runtime compatibility level is 1.

Compatibility levels change only when existing extension-facing API is
altered or removed. Adding new API does not raise the level. When the
Runtime raises its level, extensions declaring a lower level are deprecated:
they still load, remain supported, and keep working, and their load metadata
carries `deprecated = true` with an explicit `warning` naming the declared
and current levels. An extension declaring a level above the Runtime's
requires a newer Runtime and is rejected with an error naming both levels.
A missing or non-integer `compatibility`, or a missing `aither_version`, is
a manifest error. The former `aither_api` range field is no longer
supported; a manifest declaring it is rejected with a migration error.

```lua
return {
    name = "com.acme.greeting",
    version = "1.0.0",
    aither_version = "0.7.0",
    compatibility = 1,
    entrypoint = "init",
    requires = { "com.acme.base >= 1.0.0" },
    provides = {
        tool = { "com.acme.search" }
    }
}
```

Dependencies use an extension name with an optional version constraint such as
`com.acme.base >= 1.0.0`. Supported operators are `>`, `>=`, `<`, `<=`, and
`=`/`==`; versions may contain one to three numeric components. Dependencies
must be selected for loading and are started before their dependents. Missing,
incompatible, cyclic, or failed dependencies mark only the affected extension
as failed.

`provides` declares optional extension capabilities. Aither exposes the
capability names, owning extension, and available operations through
`runtime:extension_capabilities()`. Call an operation with
`runtime:invoke_extension_capability(kind, name, operation, arguments)`.
Conflicting claims for the same capability fail the claimants rather than
silently selecting one. These declarations do not
replace or extract built-in Runtime providers: core providers, including
Ollama, remain part of the Aither core.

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
An optional `start(instance, runtime)` hook runs after initialization; an
optional `shutdown(instance, runtime)` hook runs in reverse start order.
Registration during `initialize` and `start` is transactional: when
loading fails at any point after `initialize` begins, including
`initialize` itself, instance validation, a declared function the
instance does not provide, or `start`, the instance is shut down when
one was returned and every provider, tool, token counter, hook and
event callback registered during the load is rolled back, so no
partial registration remains and the load can be retried once the
cause is fixed. Arbitrary mutation of Runtime state outside those
registration surfaces is not transactional; extension code is
trusted.

## Typed function declarations

An extension may declare its operations in a Lua file beside the manifest,
named by the manifest `functions` field. The developer only writes the
declaration; SDKs read it from the load metadata and build typed interfaces
from it automatically, with no manual step in host code:

```lua
-- manifest.lua gains: functions = "functions"
-- functions.lua
return {
    greet = {
        description = "Greets by name",
        params = {
            name = "string",
            excited = { type = "boolean", optional = true }
        },
        returns = {
            type = "table",
            fields = {
                greeting = "string",
                tags = { type = "array", items = "string" }
            }
        }
    }
}
```

Types come from the closed set the transport already carries. `integer`
and `float` are explicit because `number` is ambiguous in typed
languages; `number` remains only for values that genuinely accept both.
A parameter, a table field or the return value may declare
`optional = true`, and numeric types may declare `min` and `max`
bounds. Array `items` and map `values` may not declare `optional`:
the transport has no absent array item or map value to carry, so the
declaration is rejected at load naming the function and field instead
of silently dropping values. Declare `optional` on the containing
array or map itself, or wrap each item or value in a table with
optional fields.

| Declared type | Lua value | Java | JavaScript | TypeScript |
| --- | --- | --- | --- | --- |
| `string` | string | `String` | string | `string` |
| `integer` | whole number | `long`, or `int` when declared `min` and `max` both fit in 32 bits; boxed `Long` or `Integer` when optional | number, validated whole at the boundary | `number` |
| `float` | number, whole values accepted | `double`, boxed `Double` when optional | number | `number` |
| `number` | number, whole or fractional | `double`, boxed `Double` when optional | number | `number` |
| `boolean` | boolean | `boolean`, boxed `Boolean` when optional | boolean | `boolean` |
| `table` with `fields` | table with exactly the declared fields | generated record, one component per field | plain object with the declared fields | generated interface |
| `table` without `fields` | any table, open | `Map<String, Object>` | plain object | `Record<string, unknown>` |
| `array` with `items` | dense array of the item type | `List` of the item type, boxed | array of the item type | item type followed by `[]` |
| `map` with `values` | table with string keys | `Map<String, V>` of the value type | plain object | `Record<string, V>` |

Field names keep their declared spelling on the wire. Generated Java
record components and methods convert `snake_case` to `camelCase`;
JavaScript and TypeScript keep the declared names. A function with no
declared `params` takes no argument in the generated interface; a
function with no declared `returns` returns nothing and its result is
not validated.

Generated type names are short and predictable. Params and result types
are the function name plus `Params` or `Result`, such as `RenderParams`
and `RenderResult`. A nested table type is named after its field alone,
so the `event` field generates `Event` and its `cost` field generates
`Cost`, never a stacked path name. A table declaration may carry an
explicit `name` when the developer wants a different type name, for
example `{ type = "table", name = "EventCost", fields = { ... } }`.
When two declarations would generate the same type name, generation
fails naming both declarations; rename one with an explicit `name`.
Generated Java record components are ordered alphabetically by field
name, so the `greet` params above generate
`record GreetParams(Boolean excited, String name)`.

Range and precision rules:

- `integer` accepts a whole number within the signed 64-bit range. A
  fractional value fails at the boundary naming the extension, the
  function and the field, for example `function count argument n must
  be integer, got fractional number 3.5`. Declared `min` and `max`
  bounds are enforced the same way, and Java narrows to `int` only when
  both bounds are declared and fit in 32 bits.
- Transport numbers are IEEE 754 doubles, so an `integer` beyond
  2^53 in magnitude loses exactness when it crosses between an SDK
  host and the Runtime, in Java as well as in JavaScript and
  TypeScript. Declare `min` and `max` within the safe range when
  hosts must read the value exactly. A Lua host calling
  `runtime:invoke_extension` directly keeps native Lua integers.
- `float` and `number` must be finite. NaN and infinities fail at the
  boundary in both directions.
- `optional = true` means the value may be absent, and is supported
  on parameters, table fields and the return value. Absent optional
  fields arrive as `null` in Java records and `undefined` in
  JavaScript. A required field that is absent fails naming the field.
  `optional` on array `items` or map `values` is a declaration error:
  an absent item would be a hole in the Lua table rather than a dense
  array, and an absent map value would be a missing key, so neither
  can cross the transport. The SDK declaration parsers and code
  generators reject the same declarations when they are built without
  the loader.
- A table with declared `fields` rejects undeclared fields in both
  directions, so declaration drift fails loudly instead of passing
  silently. Use an open `table` only when keys are genuinely dynamic,
  such as label sets. `fields` must declare at least one field; omit
  it for an open table.
- `array` values must be dense, with no holes and no extra keys. `map`
  keys must be strings.

The loader validates the declaration once, fails loading when a declared
function is not provided, and carries the normalized declaration in the load
metadata under `functions`. Every declared call is validated at the
boundary: unknown or missing arguments and wrong argument types fail before
the operation runs, and a result that violates the declared return fails
before it reaches the host. Errors name the extension, the function and the
field. Undeclared operations remain callable without validation.

The declaration is part of the extension compatibility contract: adding a
function does not raise the manifest `compatibility` level, changing or
removing an existing function signature does.

### The declaration document

Every SDK and build tool builds its typed surface from one normalized
document, produced by the Lua Runtime: the manifest identity and
version fields, the compatibility gate result, and the normalized
`functions` table. `runtime:read_extension_declaration(manifest_path)`
in Lua, `runtime.readExtensionDeclaration(manifestPath)` in Java and
JavaScript, returns that document without loading or executing the
extension: the entrypoint is never evaluated, `initialize`/`start`
never run, and nothing is registered in the Runtime. The manifest and
declaration chunks are evaluated in an empty environment, exactly as
the loader evaluates them, so reading is not static parsing and not a
sandbox; the files remain trusted code. The same normalized
`functions` table is carried in load metadata when the extension is
loaded, so build-time and load-time declarations cannot drift.

SDKs must not re-read the extension's Lua files themselves. A new SDK
implements its typed interface generation from this document alone, in
whatever build tool that language uses, the same way the Java Maven
plugin and the JavaScript type generator do today. That is the
contract future SDKs consume; the declaration format is versioned by
the manifest compatibility level, not by each SDK.

Java has three paths, and the annotation processor is the main one.
The annotation processor and the `aither-maven-plugin` in this section
are part of the upcoming 0.9.0 release: they are not in the published
0.8.0 packages, so the `0.9.0` dependency snippets below resolve only
from a CI-built artifact or a local install until 0.9.0 is published.
A static extension is declared in the consumer code itself:

```java no-compile
import io.aither.sdk.runtime.AitherExtensions;
import io.aither.sdk.runtime.AitherRuntime;

@AitherExtensions("metrics")
public class Main {
    AitherRuntime runtime;
    MetricsExtension metrics =
        runtime.loadExtension(MetricsExtension.class);
}
```

The SDK ships the Aither Extension Processor, a standard
javax.annotation.processing processor. It reads the
installed extension's declaration as a literal table, never
executing extension code in the compiler, and generates the
interface and its records as a new source file in the annotated
element's package during the same `javac` invocation, in the Lombok
model and without any internal javac API. One normal build resolves
the generated type; there is no generation program, no build plugin
to declare and nothing generated or compiled after loading.
The generated interface embeds the conventional manifest path
resolved at build time, so the annotation alone is enough and the
load site repeats no path. Both load forms are valid and neither is
deprecated: `loadExtension(MetricsExtension.class)` loads by the
embedded convention, and
`loadExtension("extensions/metrics/manifest.lua", MetricsExtension.class)`
loads from the explicit path, for an extension installed outside the
conventional location or when the call site prefers stating it.
`loadExtension` returns the typed handle ready and validates the
extension against the identity embedded in the generated interface,
name, version, compatibility level and declaration fingerprint,
before the extension is loaded: the identity is checked against the
declaration document first, so loading a different build than the
application was compiled against fails naming the divergent field
without `initialize` or `start` ever running and without leaving a
loaded extension behind. An IDE without annotation processing enabled for the project may mark the
generated type unresolved until a build or a project synchronization
runs the processor; no IDE plugin is required for the build.
Generated sources land in the build tool's standard visible
directory, `target/generated-sources/annotations` under Maven and
`build/generated/sources/annotationProcessor` under Gradle, so the
generated classes are inspectable in the project after a build or a
synchronization. Gradle consumers declare the same SDK artifact on
the `annotationProcessor` configuration as well as `implementation`:

```groovy
dependencies {
    implementation 'io.github.watashi-00:aither-sdk:0.9.0'
    annotationProcessor 'io.github.watashi-00:aither-sdk:0.9.0'
}
```

No Gradle plugin and no compiler argument are needed: the processor
locates the installed extension under `extensions/` from the build
output directory, because the Gradle compile worker does not run with
the project directory as its working directory. Compiling by hand with
javac on JDK 23 or later needs `-proc:full`, because those releases do
not run classpath annotation processors by default; Maven and Gradle
pass it when processors are present.

The processor validates the manifest and the typed function
declaration against the same contract the Runtime loader enforces,
so a manifest the loader would reject, a missing `aither_version`,
the removed `aither_api` field, a fractional or future
`compatibility`, an invalid name, entrypoint, `requires` or
`provides`, and a declaration the loader would reject, an unknown
declaration or type option, an `array` without `items`, empty table
`fields`, inverted or mistyped `min` and `max` bounds, a non-boolean
`optional`, an invalid function or field name, fails the compile
with the loader's reason instead of generating an interface for an
extension that can never load. The literal parser mirrors Lua string
escapes and numerals, so a declaration written with `\x41`, a long
bracket string or a hexadecimal bound is read as the loader reads
it; a literal it cannot represent exactly, such as a string that is
not valid UTF-8, is rejected explicitly instead of being read as a
different value. The JavaScript type generator applies the same
declaration validation to a declaration it is handed directly.
When two extensions would generate the same interface type in one package, for
example `dev.aither.metrics` and `com.acme.metrics` both generating
`MetricsExtension`, or the generated name collides with a hand-written
type, compilation fails naming both sides; annotate the extensions
from types in different packages, or rename the existing type. The
Maven plugin fails the same way when two configured extensions
generate one interface type, and its `interfaceName` or `packageName`
configuration separates them.

The Maven plugin is the explicit alternative for builds that prefer
generation as a build step, or for an extension whose declaration is
computed rather than literal: declare `aither-maven-plugin` with the
manifest path and the interface is generated in `generate-sources`,
under `target/generated-sources/aither-extensions`, from the
normalized declaration document read through the Runtime. The
generated package defaults to `${project.groupId}.extensions` and
the interface name to the extension name in PascalCase plus
`Extension`; both can be overridden per extension in the plugin
configuration. Gradle needs no plugin for the annotation path: the
processor runs in any `javac` invocation with the SDK on the
processor path, which is the default when it is a compile
dependency.

The dynamic path covers an extension only discovered at runtime,
where no generated type can exist for code that is already compiled:
write the interface yourself and pass it to
`runtime.extensionInterface(name, type)`, which creates a proxy over
it. Its methods must name declared functions, it may cover a subset,
and calls still convert through the declaration captured at load.
Operations with no declaration at all use the named escape hatch
below.

```xml
<plugin>
  <groupId>io.github.watashi-00</groupId>
  <artifactId>aither-maven-plugin</artifactId>
  <version>0.9.0</version>
  <executions>
    <execution>
      <goals>
        <goal>generate-extension-interfaces</goal>
      </goals>
    </execution>
  </executions>
  <configuration>
    <extensions>
      <extension>
        <manifest>extensions/metrics/manifest.lua</manifest>
      </extension>
    </extensions>
  </configuration>
</plugin>
```

In JavaScript, `runtime.extensionInterface(name)` builds the handle
from the declaration captured at load, and `generateExtensionTypes`
emits the matching TypeScript declarations. Because the declaration
document can be read without loading, a build script can also
generate those types before the application ever runs:
`generateExtensionTypes(document.name, document.functions, interfaceName)`
with the document from `readExtensionDeclaration`.

Declared functions only run through that typed handle in the Java and
JavaScript SDKs. The generic escape hatch is named for what it is,
`invokeUndeclaredExtensionOperation`, and it rejects declared functions
by name, as does `invokeUndeclaredExtensionCapabilityOperation`. The
generic `invoke` method also refuses extension loading and dispatch, so
there is no untyped path around the declaration. The escape hatch exists
for operations of extensions that ship no declaration. The Lua Runtime
keeps `runtime:invoke_extension` for Lua hosts and for an extension
calling another extension, where values stay native Lua tables.

An extension may be split across several files: the loader puts the
extension directory on `package.path` while extension code runs, so
the entrypoint can `require` internal modules, and declared
functions may be implemented in those modules. The directory is not
left on `package.path` after loading; it is applied again while an
operation or the shutdown hook runs and while provider factories are
resolved at Runtime start, so a lazy `require` of an internal module
works in those places without one extension shadowing another
extension's or the host's modules outside its own calls. Callbacks
the Runtime invokes later, hooks, tools, token counters and event
callbacks, should require their internal modules during
`initialize` and capture them, because the extension directory is
not on the search path when they run. Namespace internal module
names, because Lua caches modules by name across extensions. An
extension may also use another extension from inside its own operations through `runtime:invoke_extension`, declaring
the dependency in the manifest `requires` list so loading order and
version checks apply; a missing or incompatible dependency fails loading
explicitly instead of failing at call time.

## Accessing the Runtime and Lua utilities

The `runtime` passed to `initialize(runtime, config)` is the same Runtime
managed by the host, not a separate or reduced instance. An extension can keep
that reference in its operation closures and call public Runtime methods while
the Runtime is running, such as `status`, `chat`, `embed`, and the Aitheron
lifecycle methods. Operations do not need a Runtime argument on every call.
The [echo extension](../examples/runtime/extensions/echo/init.lua) demonstrates this
by reading the Runtime status from an operation.

The loader also adds the extension directory to Lua's `package.path`
while extension code runs and preserves the host's existing search
paths, restoring them afterwards. This lets extensions use
`require` for their own files and Lua modules available in the Aither Runtime.
The Java SDK and the C host configure the bundled Runtime paths automatically.
Although internal Aither Lua modules may be importable, only APIs documented
for extensions should be treated as stable; internal module paths may change.

## Providers and tools

Providers can be selected by name. The built-in Ollama, OpenAI, and Anthropic
chat providers are registered as `ollama`, `openai`, and `anthropic`:

```lua
local runtime = Aither.new({
    timeout = 30,
    chat_provider = "ollama",
    chat = {
        model = "llama3.2",
        base_url = "http://127.0.0.1:11434"
    }
})
```

Extensions that register providers, tools, hooks, or token counters must
be loaded before `runtime:start()`:

```lua
return {
    initialize = function(runtime)
        runtime:register_provider("acme.chat", {
            new = function(options)
                return require("acme.chat").new(options)
            end
        })
        return {}
    end
}
```

Chat providers default to the `chat` capability. Embedding, vector-store, and
session-store providers must pass their capability as the third argument:

```lua
runtime:register_provider("acme.embedding", {
    new = function(options)
        return require("acme.embedding").new(options)
    end
}, "embedding")
```

The supported provider capabilities are `chat`, `embedding`, `vector_store`,
and `session_store`. A host can configure a provider by name before loading its
extension; the Runtime resolves that name during startup after extensions have
had the opportunity to register it.

The host loads the extension while the Runtime is `CREATED`, then starts it:

```lua
local runtime = Aither.new(config)
runtime:load_extension("/path/to/extension/manifest.lua")
runtime:start()
```

The extension's `initialize` and optional `start` callbacks run during loading.
When loading before `runtime:start()`, those callbacks should limit themselves
to registration and setup that does not require a running Runtime.

## Runtime access from extensions

An extension receives the live Runtime object in its lifecycle callbacks. It
is not a reduced Runtime facade: extension code can call documented public
Runtime methods when the Runtime is in a state that permits the operation.
For example, an extension operation can call `runtime:chat`,
`runtime:embed`, `runtime:index_documents`, or `runtime:retrieve`. Calls that
require a running Runtime cannot be made during initialization, which occurs
before the host starts it.

The extension access paths are:

| Runtime capability | Extension access |
| --- | --- |
| Chat, embeddings, indexing, retrieval, Aitherons, and persistence | Call the corresponding documented Runtime methods on the Runtime object. |
| Provider registration | Call `runtime:register_provider` during initialization, before `runtime:start()`. |
| Tool registration | Call `runtime:register_tool` before start; the host must also allow the tool through `tools.allow`. |
| Token counter registration | Call `runtime:register_token_counter` before start; the host selects the counter by name per Runtime or per Aitheron. |
| Provider and tool hooks | Call `runtime:use_hook` before start. Hooks run only at their documented hook points; they are not general event listeners. |
| Extension operations and declared capabilities | The host invokes them with `runtime:invoke_extension` or `runtime:invoke_extension_capability`. |
| Chat and tool events | Consume events from a specific Lua chat stream or inspect `runtime:tool_events()`. Events are not broadcast to all extensions. |
| Observability events | Register `runtime:use_event(callback)` during initialization, before start, or poll with `runtime:poll_events()` and read `runtime:usage_snapshot()`. Payloads are redacted unless the host opted in. |

Extensions are trusted code in the Runtime's Lua state and are not sandboxed.
Manifest `provides` declarations describe extension operations; they do not
grant or restrict access to Runtime methods. Tool permissions are different:
the host must explicitly allow a registered tool. Only documented public
Runtime methods are a supported extension contract; internal module paths can
change. The standalone HTTP service does not expose extension invocation or
internal tool events.

The same initialization point can register hooks:

```lua
return {
    initialize = function(runtime)
        runtime:use_hook("before_provider", function(messages)
            -- Return replacement messages when needed.
        end)
        return {}
    end
}
```

Tools are registered on the Runtime and denied unless the host allows their
name in `tools.allow`:

```lua
runtime:register_tool({
    name = "get_time",
    description = "Get the current time",
    input_schema = { type = "object" },
    handler = function(arguments)
        return os.date("!%Y-%m-%dT%H:%M:%SZ")
    end,
    timeout = 1000
})
```

The provider, tool, and token counter registries, along with hook
registration, freeze when `runtime:start()` completes. Registration afterward returns `registry_frozen`.
Registry names must match
`^[a-z][a-z0-9_.%-]{0,63}$`.

Extensions that do not register providers, tools, hooks, or token counters
may also be loaded after the Runtime starts.

Registry errors use short codes:

| Code | Meaning |
| --- | --- |
| `registry_duplicate` | A name is already registered. |
| `registry_invalid_name` | The name has an invalid format. |
| `registry_invalid_entry` | A provider or tool entry is invalid. |
| `registry_unknown` | The requested name is not registered; the message lists available names. |
| `registry_frozen` | Registration was attempted after the Runtime started. |

## Tool calls

When a chat provider requests a tool call, the Runtime executes registered and
allowed tools, sends the tool result back to the provider, and repeats until
the provider returns a normal response. Tool calls are limited by
`max_tool_steps` (default 8, maximum 65536) and `max_tool_result_bytes`
(default 65536, maximum 16777216). Both are Runtime configuration options;
the Java builder exposes them as `maxToolSteps(...)` and
`maxToolResultBytes(...)`, and the JavaScript host configuration uses the
same `max_tool_steps` and `max_tool_result_bytes` keys. An
Aitheron tool policy is enforced at execution time, not only when tools are
offered to the provider: a requested tool outside the policy returns a
`tool_not_available` result without running its handler. A provider response
with duplicate tool call ids is rejected before any handler runs.
Providers return normalized calls on `response.message.tool_calls`, with each
entry containing `id`, `name`, and an `arguments` object. Provider adapters map
that representation to their native request format.

The host must allow a tool explicitly:

```lua
local runtime = Aither.new({
    timeout = 30,
    tools = { allow = { "get_time" } }
})
```

Tool handlers run synchronously under the configured Lua instruction limit.
The tool `timeout` is in milliseconds (default 30000). A handler receives
`(arguments, context)`, where `context.timeout` is the effective remaining
timeout in seconds and `context.deadline_ms` is its monotonic deadline. A
handler that blocks in I/O blocks the owning thread and cannot be preempted
while blocked. Tool results are truncated to `max_tool_result_bytes`.

Lua tool handlers are trusted code running on the Runtime owner thread. The
instruction and time limits guard against runaway Lua code; they are not a
sandbox or a security boundary.

Tool arguments and results are not added to debug logs or events unless the
host opted in to bounded observability payloads. The Runtime exposes
`tool_call_started` and `tool_call_finished` through `runtime:tool_events()`,
chat streams, and scheduled Aitheron stream events. `tool_events()` returns
the Runtime-wide log in recording order, bounded to the most recent 1024
events across every turn and stream, so interleaved streams keep each
other's events. These events include only the
tool-call ID, name, success flag, and duration. Structured observability
events (provider, tool, retrieval, embedding, agent step and run, retry, and
hook failure spans with usage and host-priced cost) are available to an
extension that registers `runtime:use_event` before start or polls
`runtime:poll_events()`; see the [observability guide](observability.md).
Metrics exposure built on those events belongs to the extension: the Runtime
core does not serve metrics.
The standalone service keeps its documented `delta`/`completed` SSE format and
does not forward internal tool events.

An Aitheron turn is committed only after the final provider response. Its
history includes the assistant tool-call messages, tool results, and final
assistant response. Session stores may accept these intermediate messages as
the optional fifth `tool_messages` argument to `append_turn`; the built-in
memory, PostgreSQL, and outbox stores preserve them.

## Hooks

Register hooks before `runtime:start()`. They run synchronously in registration
order under `limits.max_instructions_per_call`. Each hook receives a deep copy
of its input, so mutating it does not change the Runtime's messages or history.

```lua
runtime:use_hook("before_provider", function(messages)
    local copy = {}
    for index, message in ipairs(messages) do
        copy[index] = message
    end
    copy[#copy + 1] = { role = "system", content = "Use concise answers." }
    return copy
end)

runtime:use_hook("after_provider", function(response)
    -- Observe a copy of the provider response.
end)
```

`before_provider` may return replacement messages. `before_tool` receives a
copy of the tool arguments and a second context argument containing the tool
name; it may return replacement arguments. Both `before_*` points can return
`{ abort = "reason" }` to fail the execution. A failure or instruction-limit
exhaustion in a `before_*` hook fails closed with `hook_failed` or
`hook_aborted`. `after_provider` and `after_tool` are observers; their errors do
not change the result and are available through `runtime:hook_errors()`.
Each observer failure also emits a Runtime event with `type = "hook"`, the hook
point as `operation`, and `error_code = "hook_failed"`.
`hook_errors()` retains the most recent 128 errors. `after_tool` receives the
tool name, arguments, result, and short error code.

Hooks are trusted extension code, not a sandbox. `before_provider` can inspect
the full message history, including tool results; `after_provider` can inspect
the provider response. Tool hooks can inspect the arguments and results for
their calls. Hook error records contain only the hook point, registration
index, and a generic error code, not the thrown message or chat data.

## Structured output

The host can request validated JSON output per chat call:

```lua
local response = runtime:chat(messages, {
    response_format = {
        type = "json_schema",
        schema = {
            type = "object",
            properties = {
                answer = { type = "string" },
                confidence = { type = "number", minimum = 0, maximum = 1 }
            },
            required = { "answer", "confidence" },
            additionalProperties = false
        }
    }
})
print(response.parsed.answer)
```

The provider must declare `supports_structured_output = true`; otherwise the
call fails before contacting it. The Ollama adapter sends the schema using its `format` field; OpenAI uses the
Responses API `text.format` field; Anthropic uses `output_config.format` on
models that support structured outputs. The supported schema subset includes
`type`, `properties`,
`required`, `items`, `enum`, numeric `minimum`/`maximum`, and boolean
`additionalProperties`.

Non-streaming calls retry invalid JSON or schema results once by default, using
a corrective user message. Set `max_repairs` to change this count; exhausted
repairs fail with `invalid_structured_output`. Streaming calls do not repair;
their completed event contains `response.parsed`, and `max_repairs` must be
zero. The schema is a host-side chat option and is not accepted by the
standalone service API.

## Loading one extension

`load_extension` takes the path to the extension's `manifest.lua` file, not
just its containing directory. Load it before starting the Runtime when it
registers providers, tools, hooks, or token counters. An extension that
only adds operations
can also be loaded after the Runtime starts:

```lua
runtime:start()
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
adds the manifest's directory to Lua's package search path while
extension code runs so the extension can `require` its own Lua
files, and restores the host search paths afterwards. Use unique
package names for extension-internal dependencies. Use `load_extensions` for any manifest with `requires`; the
single-extension operation intentionally rejects dependency-bearing manifests
because it cannot resolve or order their dependency graph.

## Loading multiple extensions

`load_extensions` requires an options table. Declare one or more local sources
using paths relative to the host process's current working directory:

```lua
local loaded = runtime:load_extensions({
    sources = {
        { type = "local", path = "extensions" }
    }
})
```

Every child directory containing a `manifest.lua` is loaded in path-sorted
order unless dependencies require another order. The method returns metadata
for successful and failed extensions, including `name`, `version`, `source`,
`state`, and (on failure) `error`. Started extensions also report
`aither_version`, `compatibility`, and `deprecated`; a deprecated extension
additionally carries the explicit deprecation `warning` described above.
`load_extension` returns the same metadata for a single extension. States
are `STARTED`, `FAILED`, and `STOPPED`; a failure in one extension does not
prevent independent extensions from loading. Directories without a manifest
are ignored. Discovery is not recursive. A missing source path is an error.

The options table can declare multiple local sources, filter by enabled
extension names, and pass configuration by extension name:

```lua
local loaded = runtime:load_extensions({
    sources = {
        { type = "local", path = "extensions" }
    },
    enabled = { "com.acme.greeting" },
    config = {
        ["com.acme.greeting"] = { prefix = "Hello, " }
    }
})
```

An omitted `enabled` list loads all discovered local extensions. An explicitly
empty list loads none; manifests are still evaluated during discovery.
Extensions without an entry in `config` receive an empty table. When both local
and LuaRocks sources provide the same extension name, local wins by default;
`source_precedence` changes that ordering.

## LuaRocks trees

LuaRocks is a distribution and installation tool, not a runtime dependency.
Install rocks into a tree, then pass that tree to Aither. The embedded Runtime
loads Lua modules directly; the host does not need a system Lua or LuaRocks
installation.

Installing an extension into the Lua 5.5 tree Aither scans requires
LuaRocks 3.13 or newer, the first release with Lua 5.5 support. Older
distribution packages may not be able to build a Lua 5.5 tree. LuaRocks is
needed for this install step, not to run the host.

The official metrics extension is published on
[luarocks.org](https://luarocks.org) as
`aither-metrics`. It only works when loaded as an extension inside Aither;
it is not a standalone Lua library and does not serve metrics by itself.
Install it into a local tree and enable `dev.aither.metrics`:

```sh
luarocks --lua-version 5.5 --tree .luarocks install aither-metrics 0.2.2-1
```

Java users then generate the typed interface during the build with the
Aither Maven plugin. JavaScript users load the extension and call
`runtime.extensionInterface`, or generate types at build time from
`readExtensionDeclaration`.

```lua
local loaded = runtime:load_extensions({
    sources = {
        {
            type = "luarocks",
            tree = ".luarocks",
            namespace = "aither.extensions"
        }
    },
    enabled = { "com.acme.search" }
})
```

The source scans
`<tree>/share/lua/<Lua version>/aither/extensions/<module>/manifest.lua`,
adds the tree's Lua and C module paths, and resolves entrypoints by their full
module name. LuaRocks sources require an explicit `enabled` list unless
`load_all = true` is set. Only load trusted code: extensions execute in the
Runtime's Lua state and are not sandboxed.

LuaRocks installs only the files the rockspec lists, so every file the loader
expects in the tree needs an entry in the rockspec's `build.modules`, keyed
by its full module name: the manifest (installed where the source scan looks
for it), the entrypoint and the typed function declaration named by the
manifest `functions` field (both resolved by module name), and any internal
module the entrypoint `require`s. A file that sits beside the manifest in
the source directory but has no `build.modules` entry is not installed into
the tree. In particular, omitting the declaration module means
`functions.lua` never reaches the tree: the loader's `require` of the
declaration fails and the extension does not load, even though the same
extension loads from a local directory where the declaration is read by
path. The official metrics extension lists all four kinds of file:

```lua
build = {
    type = "builtin",
    modules = {
        -- entrypoint = "init" installs as the package module itself
        ["aither.extensions.metrics"] = "init.lua",
        ["aither.extensions.metrics.manifest"] = "manifest.lua",
        -- functions = "functions" in manifest.lua
        ["aither.extensions.metrics.functions"] = "functions.lua",
        -- internal module required by init.lua
        ["aither_metrics.config"] = "aither_metrics/config.lua"
    }
}
```

The module names follow the namespace and the manifest fields: under the
default `aither.extensions` namespace, an extension installed as
`aither.extensions.<module>` resolves its entrypoint as that module when
`entrypoint = "init"` and as `aither.extensions.<module>.<entrypoint>`
otherwise, and its declaration as
`aither.extensions.<module>.<functions>`. Name the `build.modules` keys
exactly those module names, whatever the source files are called.

LuaRocks has no declarative post-install message. The only hook is
`hooks.post_install`, a shell command the rock runs during
installation; official Aither extensions do not use it to print text,
because executing a shell command for a message is a supply-chain
smell and quoting differs across platforms. The standardized
next-step message therefore lives where the official installation
path can print it: the `aither extension install` command of the
[aither-cli](https://github.com/watashi-00/aither-cli) prints it after
installing an official extension by name, and extension
documentation carries the same text. The message names the extension
and version and gives the next step per SDK:

```text
Installed <name> <version>.
Java: declare io.github.watashi-00:aither-maven-plugin in your build
with this extension's manifest path; the typed interface is generated
during the build.
JavaScript: load the extension and call runtime.extensionInterface,
or generate types at build time from readExtensionDeclaration.
```

For a generated rockspec, install it into a local tree with
`luarocks --lua-version 5.5 --tree .luarocks make aither-sample-search-1.0.0-1.rockspec`,
then point the Runtime's LuaRocks source at `.luarocks`.

## Scaffolding an extension

The scaffold generator lives in the
[aither-cli](https://github.com/watashi-00/aither-cli) repository, not in
the runtime. From the extension project directory, create the initial
files with:

```text
aither extension scaffold ./ --name sample-search
```

The command creates `manifest.lua`, `init.lua`, a LuaRocks rockspec, and
`test_extension.lua`. It refuses to overwrite any existing file. Update the
rockspec's source URL and project metadata before publishing.

## Using the binary SDK

The binary SDK embeds the Lua interpreter and Aither Runtime; extension source
files remain separate and are loaded at runtime. The Java SDK provides typed,
fluent options for extension discovery and calls:

```java no-compile
import java.nio.file.Path;
import java.util.List;
import io.aither.sdk.runtime.ExtensionLoadOptions;

List<?> loaded = runtime.loadExtensions(
    ExtensionLoadOptions.builder()
        .localDirectory(Path.of("extensions"))
        .enabled("com.acme.greeting")
        .configure("com.acme.greeting", "prefix", "Hello, ")
        .build()
);

// GreetingExtension and its records were generated during the build
// by the aither-maven-plugin from the extension declaration, before
// this code compiled. Loading validates the loaded extension against
// the identity embedded in the generated interface.
GreetingExtension greeting = runtime.extensionInterface(
    "com.acme.greeting", GreetingExtension.class);
GreetingExtension.GreetResult result = greeting.greet(
    new GreetingExtension.GreetParams(null, "Ada"));
```

Operations without a declaration use the named escape hatch instead:
`runtime.invokeUndeclaredExtensionOperation(name, operation, arguments)`
returns `Object` and rejects declared functions.

Load extensions before `runtime.start()` when they register startup hooks
such as observability event callbacks; the Java and JavaScript SDKs accept
extension loading in the created state for exactly that order, and also
after start for extensions that do not need it. Invoking an extension
operation still requires a started Runtime.

For an installed LuaRocks tree, replace `localDirectory(...)` with
`luaRocksTree(Path.of(".luarocks"))` and explicitly enable the extension with
`enable(...)`. The generic `invoke` method remains available for custom Runtime
operations, but not for extension loading or dispatch.

Source paths are relative to the host process's current working directory. To
load one extension with custom configuration, call `load_extension` with its
manifest path instead of also listing it in `load_extensions`.
No Aither repository checkout or per-extension native build is needed.
Applications that store extension files inside a JAR or another archive must
extract them to a real directory first; automatic archive extraction is not
part of this version.

A LuaRocks tree's Lua and C module paths are applied the same way,
only while code from that source runs, and are not left on
`package.path` or `package.cpath` after `load_extensions` returns.

The loader evaluates each `manifest.lua` chunk in an environment with no global
libraries, then validates the returned table. This restricts what the manifest
can access, but it still executes Lua code: it is not static parsing, a
sandbox, or protection against a manifest that consumes excessive CPU or
memory. Treat manifests and extension code as trusted. An extension name can
only be loaded once per Runtime. On `Runtime.stop()`, Aither calls each loaded
extension's optional `shutdown(instance, runtime)` hook in reverse load order
and reports shutdown failures.

## Runtime resource limits

The native Shim enforces finite Lua-state memory and instruction limits. Set
them through the host configuration:

```lua
limits = {
    max_memory_bytes = 67108864,
    max_instructions_per_call = 10000000
}
```

Both values must be positive safe integers; zero does not disable a limit.
Defaults are 64 MiB for the Lua state and 10,000,000 Lua instructions per
entry. The instruction hook checks every 1,000 instructions. A
`coroutine.resume` starts a fresh instruction budget, while memory is accounted
for across the lifetime of the Lua state. Exceeding either limit fails the
current Shim call with `limit_exceeded: memory` or
`limit_exceeded: instructions`; the Shim can be used again afterward.

These quotas apply when the Runtime is created through the native Shim. They
do not sandbox Lua code, limit native C allocations, or interrupt time spent
inside blocking C functions or I/O. The Shim disables `debug.sethook` so Lua
code cannot remove the instruction limit. Direct Lua Runtime use without the
native Shim validates these settings but does not enforce them.

## Scope and trust

The extension API supports Lua packages, local and LuaRocks sources, dependency
ordering, lifecycle hooks, capability metadata, and named operations. It does
not include native extension modules, unloading, or hot reload. Capability
metadata does not change or replace built-in chat, embedding, or storage
providers.

Storage adapters can still be packaged as trusted Lua modules alongside an
extension and selected explicitly through host provider configuration. See
the [persistence guide](persistence.md); the generic loader does not discover
or register those adapters automatically.

Extensions execute as trusted Lua code in the Runtime's Lua state, with access to
the libraries available to that process. Capability declarations are descriptive
and do not sandbox or restrict extensions. Only load extensions whose code you
trust. For calls from C or Java, arguments and results should use the Shim's
supported value types: null, booleans, finite numbers, UTF-8 strings, dense
arrays, and string-keyed objects.
