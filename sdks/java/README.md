# Java/JNI binding

This Java binding is a thin adapter over the generic C Shim. It provides
configuration, handle lifetime, and `invoke(method, arguments...)`; it does not
define Java-specific chat, embedding, or lifecycle operations. Runtime behavior
and provider/model selection remain in Lua.

The value bridge supports `null`, `Boolean`, finite `Number`, `String`,
`List`, and string-keyed `Map` values. Lua arrays and objects return as Java
`List` and `Map` values. Calls return generic values; use
`invokeWithoutResult` when a Lua method's return value is not needed. Calls on
one Runtime handle are serialized by the Java wrapper.

Example:

```java
import io.aither.sdk.AitherRuntime;
import java.util.List;
import java.util.Map;

Map<String, Object> config = Map.of(
    "chat", Map.of(
        "provider", "ollama",
        "mode", "local",
        "model", "llama3.2:latest"
    )
);

try (AitherRuntime runtime = AitherRuntime.create(new AitherRuntime.Config(
    "examples/native_shim_bootstrap.lua",
    "src/?.lua;src/?/init.lua",
    "build/native/lua/?.dll",
    config
))) {
    runtime.invokeWithoutResult("start");
    Object response = runtime.invoke(
        "chat",
        List.of(Map.of("role", "user", "content", "Say hello briefly."))
    );
    runtime.invokeWithoutResult("stop");
}
```

The Java wrapper does not inspect or transform the response; applications can
interpret the returned map using their own types.

## Build

Build the native Shim and JNI library from the repository root. Set `JAVA_HOME`
to a JDK installation before configuring:

```powershell
$env:JAVA_HOME = "C:\Path\To\JDK"
cmake -S .\native -B .\build\native -G Ninja `
  -DCMAKE_C_COMPILER=clang-cl `
  -DAITHER_BUILD_JAVA_SDK=ON `
  -DLUA_INCLUDE_DIR="$PWD\native\.deps\lua-5.5.1\include" `
  -DLUA_LIBRARIES="$PWD\native\.deps\lua-5.5.1\lua55.lib"
cmake --build .\build\native
mvn -f .\sdks\java\pom.xml package
```

## Run the examples

From the repository root, make the Lua runtime DLL discoverable and add the
native build directory to Java's library path:

```powershell
$luaDirectory = Split-Path (Get-Command lua.exe).Source
$env:PATH = "$luaDirectory;$PWD\build\native;$env:PATH"
$nativePath = (Resolve-Path .\build\native).Path.Replace('\', '/')
New-Item -ItemType Directory -Force .\sdks\java\target\examples | Out-Null
javac -cp .\sdks\java\target\classes `
  -d .\sdks\java\target\examples `
  .\sdks\java\examples\io\aither\sdk\ChatExample.java `
  .\sdks\java\examples\io\aither\sdk\JniBoundarySmokeTest.java
java "-Djava.library.path=$nativePath" `
  -cp ".\sdks\java\target\classes;.\sdks\java\target\examples" `
  io.aither.sdk.ChatExample "Say hello briefly."
java "-Djava.library.path=$nativePath" `
  -cp ".\sdks\java\target\classes;.\sdks\java\target\examples" `
  io.aither.sdk.JniBoundarySmokeTest
```

The smoke test uses a deterministic Lua echo provider, so it does not require
Ollama. It verifies generic argument/result conversion, host configuration,
and UTF-8 round-tripping across Java → JNI → C Shim → Lua.
