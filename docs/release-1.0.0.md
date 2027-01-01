# Aither 1.0.0

Aither 1.0.0 freezes the Java and TypeScript SDK surfaces. Stable
symbols follow Semantic Versioning in 1.x; the raw escape hatches
listed as experimental in the freeze documents may still change in a
minor release with a migration note.

The freeze decision and its exact commits are recorded here and in the
freeze documents:

- Java: frozen on 2026-12-26 in merge commit
  `b11f2f251c3c267d2e654c9a7017edddb900ad88` (#368), documented in
  [java-api-freeze.md](java-api-freeze.md), with the enumerated public
  surface in
  [sdks/aither-java/api/java-api.txt](../sdks/aither-java/api/java-api.txt).
- TypeScript: frozen on 2026-12-30 in merge commit
  `cf0f1615d9f710a6b02fe66c6b2e10880a385ab1` (#383), documented in
  [typescript-api-freeze.md](typescript-api-freeze.md), with the
  enumerated public surface in
  [sdks/aither-js/api/typescript-api.txt](../sdks/aither-js/api/typescript-api.txt).
- The listings shipped in 1.0.0 are the listings in this tree. Before
  the tag, #389 expanded the typed-error registry from 63 to 88 codes
  by registering codes the Runtime already emitted, and updated both
  listings in the same change. After the 1.0.0 tag, a breaking change
  to a stable symbol requires an explicit decision recorded on #356
  or a successor issue, not only a pull request description.

## Highlights

- Java and TypeScript errors carry the same closed 88-code registry:
  Java `AitherException` and TypeScript `AitherError` expose the
  canonical code, category, retryable flag, and the original wire
  string as the raw code. CI checks the registry table, both SDK
  registries, the Runtime emissions, and both API listings against
  each other, and a conformance matrix exercises every error category
  in both SDKs.
- The projected host wait no longer parks while a ready task exists,
  shared tables are memoized across the host boundary, and Anthropic
  streaming accumulates block deltas as parts instead of rebuilding
  strings quadratically.
- The differential benchmark fake provider now listens with the
  declared backlog of 512 instead of Python's default of 5. The
  published differential table remains the 2026-12-21 measurement,
  labelled with its date, environment, and commit in
  [performance.md](performance.md); no newer differential table is
  claimed for this release.
- Release integrity is bound to the validated bytes. A dry run
  produces the candidate artifacts, AitherTest validates those exact
  bytes, and publishing requires the candidate hash manifest unless
  an unbound release is explicitly allowed and recorded. The release
  also produces CycloneDX SBOMs, attests the Maven jars before upload,
  and records what is and is not reproducible.
- Artifact signing is documented per channel in CONTRIBUTING.md:
  npm provenance, Maven Central GPG signatures and jar attestation,
  and cosign signatures for the Docker image and GitHub Release
  assets, with a documented negative test for tampered artifacts.
- Release recovery hardening from the 0.9.0 publish remains in place:
  npm waits for registry propagation and verifies integrity, the
  Maven bundle gate accepts unsigned Central checksum files while
  verifying their contents, and the darwin recovery fetch is pinned
  to the published commit.

## Breaking changes and migration

- TypeScript: `AitherError.code` is the closed `AitherErrorCode`
  union instead of a free string. Branch on canonical codes such as
  `provider_connection_failed`, not legacy kinds such as `transport`;
  read `rawCode` when the original wire string matters. Failures
  without a structured code report `internal_error`, and unrecognized
  codes report `unknown`.
- TypeScript: the `AitherError` constructor accepts only registered
  codes.
- TypeScript: direct construction of `AitherRuntime`, `ChatStream`,
  and `AgentStream` is a type error. Use `createRuntime` or
  `AitherRuntime.create` and the streams returned by the Runtime.
- Exhaustive switches over SDK unions need a default branch: union
  members may be added in a minor release.

## Known limitations

- **Platform code signing is not in place (#365).** macOS arm64
  binaries are ad-hoc signed only, with no Developer ID signature and
  no notarization, so Gatekeeper treats downloaded artifacts as coming
  from an unidentified developer. Windows x64 binaries carry no
  Authenticode signature, so SmartScreen does not recognize a verified
  publisher. Cosign signatures, npm provenance, Maven GPG signatures,
  and jar attestation cover artifact integrity and origin; they do
  not replace platform code signing, and neither Gatekeeper nor
  SmartScreen consults Sigstore. This stays open until the project
  holds the paid Apple Developer and Windows code-signing credentials
  the two platforms require.
- macOS Intel is not built. Supported SDK platforms are Windows
  x86_64, Linux x86_64 and ARM64, and macOS arm64 (Apple Silicon,
  macOS 11 or newer).
- Lua extensions are trusted code, not a sandbox.
- Hybrid search, sparse vectors, reranking, and query expansion are
  outside the 1.0 contract.
- The differential benchmark table is the 2026-12-21 measurement. A
  clean rerun on an idle machine is still owed before that table is
  replaced.
