# Language bindings

Each language binding adapts host-language values to the generic C ABI in
`native/include/aither/shim.h`. Bindings should stay limited to value
marshalling, resource management, and idiomatic error handling. They must not
reimplement Runtime methods or contain provider, protocol, or model-selection
logic.

The shared C Shim owns Lua VM creation, bootstrap execution, generic method
dispatch, and conversion between the C value tree and Lua values. New language
bindings belong in their own subdirectories; see [`java/`](java/).
