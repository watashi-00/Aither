# Language bindings

Each language binding adapts host-language values to the generic C ABI in
`native/include/aither/shim.h`. A binding may provide idiomatic, typed
convenience methods, but those methods must delegate to the Lua Runtime rather
than reimplement its behavior. Provider, protocol, and model-selection logic
remain in Lua.

The shared C Shim owns Lua VM creation, bootstrap execution, generic method
dispatch, and conversion between the C value tree and Lua values. New language
bindings belong in their own subdirectories; see [`java/`](java/) for the typed
chat and embedding facade.

## Repository layout

- `../native/` contains the shared C ABI and transport modules.
- `../src/aither/` contains the shared Lua Runtime, host bootstrap, and provider
  registry.
- `java/` contains the Java/JNI binding, its public Java API, and Java examples.
- `test-fixtures/lua/` contains deterministic Lua fixtures reusable by SDK
  integration tests; these are not part of an SDK's runtime bundle.

All bindings use the same production bootstrap at
`src/aither/host/bootstrap.lua`. SDK-specific code should adapt the host
language to the C ABI, not copy the Runtime bootstrap or provider-selection
logic.

Published SDK artifact names use the `aither-<language>` prefix, for example
`aither-java`. The embedded Runtime, C Shim, and optional standalone service
are separate distributions rather than SDK-specific copies.
