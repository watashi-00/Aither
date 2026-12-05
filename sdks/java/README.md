# Java SDK

The Java SDK manages the embedded Runtime lifecycle and provides typed chat
and embedding APIs. Applications configure the providers they use and work
with Java messages and response types; Lua bootstrap paths and native Shim
calls are internal SDK details.

```java
import io.aither.sdk.AitherRuntime;
import java.util.List;

try (AitherRuntime runtime = AitherRuntime.builder()
    .chatProvider("ollama", "llama3.2:latest")
    .embeddingProvider("ollama", "nomic-embed-text:latest")
    .build()) {
    AitherRuntime.ChatResponse response = runtime.chat(
        List.of(AitherRuntime.ChatMessage.user("What is Aither?"))
    );
    System.out.println(response.message().content());

    AitherRuntime.Embedding embedding = runtime.embed("Text to embed");
    System.out.println(embedding.model() + ": " + embedding.dimensions());
}
```

`build()` starts the Runtime, and closing it stops and releases the native
resources. Provider selection and model behavior still belong to Lua. Provider
options that are not covered by the short model overload can be passed as a
map:

```java
import java.util.Map;

AitherRuntime.builder()
    .chatProvider("ollama", Map.of(
        "model", "llama3.2:latest",
        "mode", "cloud",
        "api_key", System.getenv("OLLAMA_API_KEY")
    ));
```

Chat generation options can be passed as a map to `chat(messages, options)`.
The generic `invoke(method, arguments...)` method remains available for custom
Lua Runtime extensions; use `chat` and `embed` for the standard capabilities.

## Runtime files

The SDK resolves the repository Runtime files from the current working
directory by default. If the application starts elsewhere, set
`-Daither.home=<runtime-root>` once; individual bootstrap and Lua search paths
are not part of the application API. The JNI library and Lua shared library
must still be discoverable by the operating system.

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

The smoke test uses deterministic Lua providers, so it does not require Ollama.
It verifies generic value conversion and typed chat/embedding results across
Java → JNI → C Shim → Lua.
