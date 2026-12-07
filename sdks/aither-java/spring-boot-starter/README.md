# Aither Spring Boot Starter

`aither-spring-boot-starter` provides optional Spring Boot auto-configuration
for `AitherRuntime` and `AitherClient`. It targets Spring Boot 4.2.0 and Java
17 or newer. Its Spring Boot dependencies are optional; their versions are
managed against the Spring Boot 4.2.0 BOM used to build the starter.
Applications remain in control of their Spring dependency versions.

## Dependency versions

| Dependency | Version | Scope |
| --- | --- | --- |
| Java | 17 or newer | Required |
| `aither-sdk` | 0.2.0 | Required |
| `aither-service-client` | 0.2.0 | Optional; required for `AitherClient` |
| Spring Boot | 4.2.0 | Optional |

## Dependencies

Add the starter and the optional service client when the application needs an
`AitherClient` bean:

```xml
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-spring-boot-starter</artifactId>
    <version>0.2.0</version>
</dependency>
<dependency>
    <groupId>io.github.watashi-00</groupId>
    <artifactId>aither-service-client</artifactId>
    <version>0.2.0</version>
</dependency>
```

The starter depends on `aither-sdk`. Its service-client dependency and all
Spring dependencies are optional, so they are not imposed on consumers that
do not use those APIs.

## Transport and lifecycle

| `aither.transport` | Behavior |
| --- | --- |
| `embedded` | Starts one `AitherRuntime` bean with the application context. The context closes it on shutdown. Requires supported native binaries. |
| `service` | Creates an `AitherClient` using `aither.service.uri`. It does not call `AitherRuntime.builder()` or initialize native libraries. |
| `auto` (default) | Tries embedded transport first. On `LinkageError` only, selects service transport if a service URI is configured and emits one warning. Otherwise startup fails with a platform-specific message. |

In explicit embedded mode, `AitherClient` shares the context's `AitherRuntime`
and does not own its lifecycle. In auto mode, the client manages the selected
embedded Runtime and closes it when the application context closes. The starter
never launches, stops, or invokes Docker for a standalone service.
`AitherRuntimeAccess` provides borrowed access to the selected embedded Runtime
for integration modules; callers must not close it. It is empty when service
transport is selected.

Native binaries are currently bundled for Windows x86_64 and Linux x86_64
using glibc 2.17 or newer. Use service transport on other platforms. JDK 24
and newer may require the following JVM option for embedded JNI access:

```text
--enable-native-access=ALL-UNNAMED
```

The service client accepts HTTP and HTTPS endpoints. Bearer tokens are allowed
only over HTTPS or loopback HTTP; remote plaintext HTTP with a token is
rejected. HTTPS uses standard JVM certificate and hostname verification, with
an optional `SSLContext` for private trust roots.

## Configuration

The default transport is `auto`; no provider or model is selected by default.
Set the provider and model explicitly when the application will use them:

```yaml
aither:
  transport: auto
  timeout-seconds: 90
  chat:
    provider: ollama
    model: llama3.2:latest
    options:
      temperature: 0.2
  embedding:
    provider: ollama
    model: nomic-embed-text:latest
  aitherons:
    enabled: false
  service:
    uri: http://127.0.0.1:8080
    connect-timeout: 2s
    request-timeout: 30s
```

`aither.chat.options.*`, `aither.embedding.options.*`,
`aither.vector-store.options.*`, and `aither.session-store.options.*` pass
provider or adapter-specific values through to the Java Runtime builder.
`aither.timeout-seconds`, `aither.total-timeout-seconds`, and `aither.debug`
configure the embedded Runtime. Aitheron limits and concurrency settings map
to the corresponding builder options and are validated before startup.

Service properties include `aither.service.uri`, `bearer-token`,
`bearer-token-file`, `connect-timeout`, and `request-timeout`. Configure only
one token source. Token files are read as UTF-8 at startup, surrounding
whitespace is removed, and their contents are never logged. The path is
resolved relative to the application working directory.

The service URI must be an HTTP endpoint without credentials, query, or
fragment. Until HTTPS support is implemented, a bearer token is accepted only
for loopback HTTP endpoints; remote plaintext HTTP with a token fails
explicitly.

## Validation

The Maven aggregator builds this module with the runtime and service-client.
The Java CI matrix covers JDK 17, 21, and 25 on Linux and Windows. The starter
smoke tests cover service-only startup, auto fallback on native linkage errors,
and embedded Runtime lifecycle management.
