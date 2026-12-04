# AITHER
### Embeddable AI Runtime

## Development Environment

Configure the Lua module search path before running Aither.

### Windows (PowerShell)

```powershell
$env:LUA_PATH = ".\src\?.lua;.\src\?\init.lua;;"
```

### Linux (Bash)

```bash
export LUA_PATH="./src/?.lua;./src/?/init.lua;;"
```

### Running

```bash
lua -e "local Aither = require('aither'); print('Aither loaded successfully')"
```

### Requirements

- Lua 5.5.1 or later
