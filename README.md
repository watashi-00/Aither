# Aither
### Embeddable AI Runtime

## MVP: embedded embeddings

The first MVP flow lets a host application use the Lua runtime as a library and
provide its own embedding provider. Aither validates and normalizes the
provider's response; it does not include a model or make network requests.

```lua
local Aither = require("aither")

local runtime = Aither.new({
    max_agents = 10,
    debug = false,
    timeout = 5,
    embedding_provider = {
        embed = function(_, text, options)
            -- Replace this with the host's chosen embedding SDK or model.
            return {
                vector = { 0.12, -0.34, 0.56 },
                model = "example-model-v1"
            }
        end
    }
})

runtime:start()
local result = runtime:embed("Text to embed")
-- result: { vector = {...}, model = "example-model-v1", dimensions = 3 }
runtime:stop()
```

The provider must implement `embed(text, options)` and return a table with a
`vector` (a non-empty list of finite numbers) and `model` (a non-empty name).
`options.timeout` contains the configured timeout. Provider errors are
propagated to the host.

The example uses an illustrative vector, not a real semantic embedding. A real
provider can call an API or a local model. The HTTP service, batching, and vector
storage are outside this first MVP.

## Development environment

Configure the Lua module search path before running Aither.

### Windows (PowerShell)

```powershell
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
```

### Linux (Bash)

```bash
export LUA_PATH="./src/?.lua;./src/?/init.lua;;"
```

### Load the module

```bash
lua -e "local Aither = require('aither'); print('Aither loaded successfully')"
```

### Tests

```powershell
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
lua .\src\tests\runtime_test.lua
```

### Requirements

- Lua 5.5.1 or later
