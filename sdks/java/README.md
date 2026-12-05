# Java SDK

The Java SDK manages the embedded Runtime lifecycle and provides typed chat
and embedding APIs. Applications configure providers and work with Java
messages and response types; native loading and Lua bootstrap paths are
internal SDK details.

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

`build()` starts the Runtime, and closing it stops and releases native
resources. Provider selection and model behavior remain in Lua. To pass
provider-specific options, use the map overload:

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
Lua Runtime extensions.

## Native packaging

The Maven JAR contains the Java SDK, shared Lua Runtime, shared host bootstrap,
and the native libraries required by the SDK. At startup, the SDK extracts
these resources to a temporary directory, loads the native dependencies, and
points the embedded Lua VM at the extracted Runtime. Application code does not
need to set `java.library.path` or `aither.home`.

The current native artifact bundles **Windows x86_64** libraries. Other
platforms need their native build added to the JAR before they can use this
SDK. Examples are not packaged.

## Build and package

Build the native binaries first. CMake locates `lua55.dll` beside the `lua.exe`
on `PATH`; if that is unavailable, pass its path explicitly:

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

If CMake cannot locate the DLL beside `lua.exe`, add
`-DAITHER_LUA_RUNTIME_LIBRARY="C:\Path\To\Lua\lua55.dll"` to the configure
command.

The resulting `aither-java-0.1.0-SNAPSHOT.jar` includes the native DLLs and
Lua Runtime assets. Examples and test fixtures are kept outside the JAR.

## Run the examples

Examples live outside the SDK JAR and are compiled separately:

```powershell
New-Item -ItemType Directory -Force .\sdks\java\target\examples | Out-Null
javac -cp .\sdks\java\target\classes `
  -d .\sdks\java\target\examples `
  .\sdks\java\examples\io\aither\sdk\ChatExample.java
java -cp ".\sdks\java\target\classes;.\sdks\java\target\examples" `
  io.aither.sdk.ChatExample "Say hello briefly."

java -cp ".\sdks\java\target\classes;.\sdks\java\target\test-classes" `
  io.aither.sdk.JniBoundarySmokeTest
```

The smoke test is under `src/test/java` and uses the shared deterministic
fixture in `sdks/test-fixtures/lua`; run it from the repository root after
`mvn test-compile`. It does not require Ollama and verifies generic value
conversion, automatic lifecycle management, and typed chat/embedding results
across Java → JNI → C Shim → Lua.
