# Native transport and C ABI

The native layer provides byte-oriented TCP/TLS transport, a TCP listener for
the standalone service, and an in-process C Shim. Provider protocols, HTTP
framing, JSON, model selection, and routing remain in the shared Lua Runtime.

## Byte transport

Lua supplies connection parameters and byte buffers. The native transport
opens outbound TCP/TLS channels; its `receive` operation returns a byte chunk
or `nil` at EOF. It does not interpret HTTP, providers, or model names.

TLS verifies the peer certificate and requested hostname using OpenSSL's
default trust paths or `SSL_CERT_FILE`. The native worker pool supports TCP
and TLS provider I/O, but workers never access Lua state. Lua callbacks and
Runtime state transitions remain on the Runtime owner thread. DNS resolution
itself cannot be interrupted; its duration is checked against the deadline
after the resolver returns.

The provider transport interface is described in the
[provider guide](providers.md). Standalone-service networking restrictions
and deployment configuration are in the [service guide](service.md).

## Native C Shim

The Shim embeds Lua and invokes a Runtime created by a trusted Lua bootstrap
factory. The host passes provider names, models, and options as a typed value
tree; the Shim converts between those values and Lua tables:

```text
Host application -> C Shim -> shared Lua Runtime -> provider/protocol modules
```

The Shim exposes generic `aither_shim_invoke` dispatch. It does not define a
separate typed C SDK or make every internal Runtime method a supported public
API. The supported cross-language surface is documented in the
[SDK contract](sdk-contract.md).

The public ABI is in [`native/include/aither/shim.h`](../native/include/aither/shim.h).
Inputs are borrowed. Returned values and errors are owned by the caller and
must be released with `aither_shim_value_clear` and
`aither_shim_error_clear`. Initialize result and error structs to `{0}` before
first use. Calls on one Shim handle must be serialized by the host; stop the
Runtime before destroying a started handle.

After building the native targets, run the C host example from the repository
root:

```powershell
$luaDirectory = Split-Path (Get-Command lua.exe).Source
$env:PATH = "$luaDirectory;$env:PATH"
.\build\native\aither_shim_host_example.exe "Say hello briefly."
.\build\native\aither_shim_host_example.exe embed "Text to embed"
```

The first invocation exercises chat; the second exercises embeddings. The
bootstrap module, provider names, and models are configured by the example
host.

## Building

The source build instructions and C host example are in
[BUILDING.md](BUILDING.md). SDK consumers use the native libraries bundled
with their Java or JavaScript package and do not need to build the Shim.
