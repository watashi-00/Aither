# Aither 0.9.0 release preparation

This document is the prepared release record for 0.9.0. It is not a
published release until the `v0.9.0` tag and the registry publishes
exist.

## Highlights

- Java typed extensions now generate during the normal build. Declare
  `@AitherExtensions("metrics")` and the Aither Extension Processor, a
  standard `javax.annotation.processing` processor shipped in the SDK,
  reads the installed extension declaration and generates the interface
  and records in the same `javac` invocation. No separate generation
  step and no compilation after loading. The generated interface embeds
  the conventional manifest path, so
  `runtime.loadExtension(MetricsExtension.class)` needs no repeated
  path; the explicit-path overload remains valid and is not deprecated.
- `aither-maven-plugin` ships as the explicit alternative for builds
  that prefer generation as a build step, or for an extension whose
  declaration is computed rather than literal.
- Cancellation interrupts an in-flight provider call instead of only
  taking effect between steps. A cancelled call is not retried and does
  not fall back to another provider.
- Native builds compile the bundled Lua 5.5.1 sources from the pinned
  Umbra fork commit `7579fc9d7ed90240487251dfb69168f8e64e9294`,
  byte-identical to the upstream v5.5.1 tag, with per-platform build
  caches keyed by that commit. The Windows `lua55.dll`, its import
  library, and `lua.exe` are now built from the same pinned sources
  with MSVC instead of coming from a third-party action. Umbra stays
  stock Lua 5.5.1 in these builds; language changes are planned only
  after Aither 1.0.0.
- The official `metrics` extension is published on LuaRocks as
  `aither-metrics` 0.2.2-1, in addition to the GitHub release. It only
  works loaded as an extension inside Aither and needs LuaRocks 3.13 or
  newer for a Lua 5.5 tree.

## Breaking changes and removed APIs

- Extension declarations no longer accept `optional` on array `items`
  or map `values`. An absent array item would be a hole in a dense Lua
  table and an absent map value would be a missing key, so neither can
  cross the transport. Migration: remove `optional` from `items` and
  `values`; model absence with an optional field on the containing
  table, or with a nullable element type declared on the field itself
  where the declaration language allows it.
- Generated Java extension interfaces are validated at load against the
  identity embedded at generation time: name, version, compatibility
  level, and declaration fingerprint. Loading a different build of the
  extension than the application was compiled against now fails at load
  naming the divergent field. Migration: rebuild the consumer after
  updating an extension, including additive updates.
- Cancellation semantics changed: cancelling now interrupts the
  in-flight provider request. Code that relied on a cancelled call
  completing in the background, or on retry or fallback after abort,
  must treat cancellation as terminal for that call.

No public API was removed in this release. The explicit-path
`loadExtension(String, Class)` overload and the dynamic proxy path for
runtime-discovered extensions remain valid.

## Maven Central quota check

December 2026 usage for `io.github.watashi-00` before this release:
11 of 12 releases, 112.1 of 150 MB, 456 of 1,000 files. Remaining:
one release, 37.9 MB, 544 files. Limits reset with the calendar month
on 2027-01-01.

The Java publish is one reactor deploy producing one deployment bundle
with all five components: `aither-sdk`, `aither-service-client`,
`aither-spring-boot-starter`, `aither-spring-ai`, and
`aither-maven-plugin`. The unsigned bundle is gated in CI at 60 files
and 16 MiB; the signed release bundle carries 16 files per component,
80 files total, with signatures adding only small files. Measured
published 0.8.0 deployment measured at the destination is
13,453,289 bytes across 64 files for four components. The 0.9.0
deployment adds the fifth component, `aither-maven-plugin`, at 16
files, and the annotation processor classes inside `aither-sdk`, which
keeps the signed bundle near 14 MB and 80 files. That fits the
remaining December quota of one release, 37.9 MB, and 544 files with
wide margin, so a December release does not need the grace period.

## Validation before tag

- Candidate builds from this branch validated in AitherTest on the
  maintainer machine, not published packages.
- Full CI green on the preparation pull request, checks listed before
  merge. The only accepted red is `docker-service` failing on a Docker
  Hub 429, rerun on that job only.
- Central bundle measured from the CI artifact against the quota
  above.
- No tag, no registry publish, and no Maven Central deployment from
  the preparation pull request.
- Known triage item from candidate validation: on Node 26, aborting
  during retry backoff does not interrupt the backoff sleep, reproduced
  consistently on the maintainer machine, while CI on Node 22 and 24
  is green. `engines` declares Node 22 or newer, so this needs a fix
  or an explicit supported-range decision before the tag.

## 1.0.0 stability checklist

Work between the 0.9.0 release and 2027-01-01, when the Maven Central
quota resets:

- [ ] Decide issue #258, enum codes, bitfields, and present-fields-only
      transports: implement before the freeze while breaking is cheap,
      or defer explicitly past 1.0.0 with compatibility living only in
      the SDKs.
- [ ] Freeze the public API surface per SDK: Java, JavaScript and
      TypeScript, Lua runtime, C ABI, HTTP service, and the extension
      manifest contract, each with its compatibility boundary written
      in `docs/sdk-contract.md`.
- [ ] SDK interface redesign pass: minimal production example at most
      15 useful lines in Java and JavaScript, typed builders, shutdown
      helpers, and no legacy surface left beside the new path.
- [ ] Clean differential benchmark table on an idle machine, same
      harness and competitor configurations, updating
      `docs/performance.md` and the site numbers together.
- [ ] External validation: at least one real consumer or contributor
      flow exercised end to end against the frozen candidate, recorded
      honestly including where it hurt.
- [ ] Umbra stays stock Lua 5.5.1 in Aither builds until 1.0.0 ships.
      Language changes, integrated transport experiments, and optional
      optimized builds start only after that, each gated on measured
      gain in the same benchmark.
- [ ] Release mechanics rehearsed: one deployment bundle, quota
      measured before tag, manual Maven Central Publish step, lockfile
      regeneration commit after npm publish, site rebuild check as a
      post-release step.
