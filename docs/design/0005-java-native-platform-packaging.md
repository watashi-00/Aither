# ADR 0005: Java native platform packaging

- Status: Proposed
- Date: 2026-12-07
- Scope: Java SDK artifact layout and future native platform expansion

## Context

`aither-sdk` currently extracts native libraries from its own JAR and supports
Windows x86_64 and Linux x86_64 (glibc 2.17 or newer). The runtime POM
packages resources under per-platform paths. The current published artifact
is intended to work without a separate native download or user-selected
classifier.

Adding macOS, Linux arm64, or musl assets increases artifact size. The
alternatives are to keep all supported native payloads in the default SDK JAR,
publish platform-specific native artifacts/classifiers, or fetch native code
at runtime. Runtime downloading would undermine offline installation,
deterministic deployment, and the self-contained SDK distribution principle.

## Decision

Recommend keeping `aither-sdk` self-contained for every platform it declares
supported. Do not introduce runtime downloads or require a user to select a
native classifier for the existing supported platforms.

Before adding each new platform, measure the compressed and uncompressed
native payload and final JAR size in CI and record those numbers in the
platform PR. Add the resource layout and clean-install smoke test for each new
platform. If the measured artifact growth is not acceptable, return with a
separate packaging proposal that compares classifier artifacts, transitive
selection behavior in Maven, user setup, offline deployment, and compatibility
with the TypeScript/JavaScript package's bundled prebuild model.

A local `aither-sdk-0.2.0.jar` built on Windows measured 2,895,374 bytes
compressed, with 6,848,909 bytes of Windows x86_64 native resources
uncompressed (2,710,146 bytes compressed). This is a Windows-only local
build, not a release artifact or a measurement of the complete Windows plus
Linux package: the Linux build outputs were not present in the local build
directory. Therefore the Linux and future-platform contribution must be
measured in platform CI before making a size claim or adding platform assets.

## Alternatives considered

1. **One self-contained JAR with all declared native platforms
   (recommended).** Preserves existing zero-configuration usage and
   predictable offline deployments, at the cost of shipping unused platform
   payloads to each user.
2. **One Java API JAR plus per-platform native artifacts/classifiers.**
   Reduces unused downloads but requires a reliable platform selection story
   in Maven and may require users to change dependency declarations. Maven
   does not automatically select an arbitrary classifier from `os.name` and
   `os.arch` for a normal transitive dependency.
3. **Download native libraries on first use.** Rejected: adds network,
   integrity, cache, proxy, and supply-chain behavior to runtime startup and
   breaks offline installation.

## Consequences and contract impact

- `aither-sdk` remains the single dependency users need for each platform the
  artifact claims to support.
- Platform support must be based on CI and clean-install tests, not merely on
  resources being present in a developer build.
- New OS/architecture combinations require loader detection, packaged
  resources, third-party notices, and a smoke test with no toolchain installed.
- Any later classifier strategy requires a compatibility and migration note
  and must keep the Java and JavaScript distribution principles aligned.

## Test plan

- For each platform build, inspect the packaged JAR for all required native
  resources and license notices and record compressed/uncompressed sizes.
- Install the artifact in a clean environment without a compiler or network
  dependency resolution beyond Maven artifacts, then run the native smoke
  test.
- Verify unsupported platforms fail during initialization with an actionable
  message naming the OS, architecture, current support matrix, and service
  transport alternative.
- Run the platform matrix on JDK 17, 21, and 25 where the dependencies support
  those runtimes.

## References

- [Java native loader](../../sdks/aither-java/runtime/src/main/java/io/aither/sdk/internal/runtime/NativeRuntimeLoader.java)
- [Java runtime POM](../../sdks/aither-java/runtime/pom.xml)
- [Java SDK guide](../../sdks/aither-java/README.md)
- [SDK distribution policy](../sdk-contract.md)
