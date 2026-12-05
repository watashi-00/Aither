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
