# Language bindings

Each language binding adapts host-language values to the generic C ABI in
`native/include/aither/shim.h`. A binding may provide idiomatic, typed
convenience methods, but those methods must delegate to the Lua Runtime rather
than reimplement its behavior. Provider, protocol, and model-selection logic
remain in Lua.

The shared C Shim owns Lua VM creation, bootstrap execution, generic method
dispatch, and conversion between the C value tree and Lua values. Language
SDKs provide idiomatic APIs over that shared runtime rather than reimplementing
provider behavior.

## Repository layout

- `../native/` contains the shared C ABI and transport modules.
- `../src/aither/` contains the shared Lua Runtime, host bootstrap, and provider
  registry.
- `aither-java/` contains the Java/JNI SDK and its public Java API.
- `aither-js/` contains the shared Node-API addon bridge, JavaScript API, and
  TypeScript declarations.
- `test-fixtures/lua/` contains deterministic Lua fixtures reusable by SDK
  integration tests; these are not part of an SDK's runtime bundle.

All bindings use the same production bootstrap at
`src/aither/host/bootstrap.lua`. SDK-specific code should adapt the host
language to the C ABI, not copy the Runtime bootstrap or provider-selection
logic.

Every embedded language SDK distribution is self-contained: it includes the
shared Lua Runtime, C Shim, and all native libraries needed on its supported
platforms. Consumers need the language runtime and a supported operating
system, not a separately installed Lua runtime, OpenSSL, compiler, or Aither
native library. The Java SDK packages these assets in its Maven JAR; the
JavaScript and TypeScript APIs share one npm package with platform-specific
native assets. SDK packages include Aither's Apache-2.0 license and the
applicable notices for bundled third-party runtimes and libraries.

The optional Java service client depends on the Java Runtime SDK for embedded
mode. In service-only mode, it uses the HTTP API and does not initialize native
libraries.

Optional Spring Boot and Spring AI integrations are published as separate Java
artifacts. They do not add Spring dependencies to the base Java SDK; see the
[Java SDK guide](aither-java/README.md) for configuration and examples.
