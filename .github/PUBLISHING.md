# Artifact Publishing (Maintainers)

The Java release includes five Maven Central artifacts:
`io.github.watashi-00:aither-sdk`, `aither-service-client`,
`aither-spring-boot-starter`, `aither-spring-ai`, and
`aither-maven-plugin`. The Spring modules are
first included in the `0.3.0` release. The JavaScript/TypeScript SDK is
published to npm as `@aither-runtime/sdk-js`. Publishing is a maintainer-only
operation; public SDK READMEs contain consumer installation and usage
instructions.

## Safe validation

The SDK orchestrator selects reusable workflows by changed paths. Changes to
the runtime core, native code, tests, or CI workflows run the complete runtime
suite and every SDK workflow. The runtime suite covers Linux and Windows; Java
also runs on JDK 17, 21, and 25, while JavaScript runs on Node.js 22/24 and Bun
on Linux and Windows. Java-only and JavaScript-only changes run their
respective SDK workflow on both operating systems. Documentation-only changes
do not run build or test suites. CI does not submit a deployment to Maven
Central; the Java package validation builds the exact Central bundle with
`skipUpload` and inventories it without uploading. Java and JavaScript
quickstarts follow their SDK
workflow; runtime persistence PoCs do not trigger the full core suite. Filters
target source roots, so new files within those roots are included automatically;
a new source root or test suite needs a CI update.

To validate a release without publishing, dispatch the **Release** workflow
(`.github/workflows/release.yml`) with `publish_release` unchecked (the
default). That is the full dry run: it requires a green `ci-gate` on the
exact dispatched commit, builds and validates the npm and Java artifacts,
builds the Docker image without pushing, and publishes nothing. A pre-tag
dry run has no darwin artifact, because CircleCI builds macOS on release
tags only and hosted macOS runners queue long enough to be cancelled;
darwin is gated on the exact CircleCI tag and commit at publish time
instead. The individual publish workflows remain as manual recovery entry
points and dry-run the same way.

Every release run verifies its version and commit before anything is built
for publication or uploaded (`scripts/ci/verify_release_ref.py`): the version
must equal the `VERSION` file at the checked-out commit, a manual publish
dispatch must name that version and the full commit SHA (`release_version`
and `release_commit`), and a `darwin_tag` must name the same version and
point at the same commit, so macOS binaries from one release can never be
bundled into another. Any divergence fails the run explicitly and publishes
nothing. A dry run may omit the version and commit, but any value it does
supply is checked the same way. In practice a manual npm or Java dispatch
runs on the release tag ref, because that is the commit CircleCI built
darwin for. Native build artifacts exchanged between GitHub Actions jobs expire
after one day.
The Java validation job also compiles the published-artifact Java quickstart
and inventories the unsigned Central bundle (five components, no aggregator,
at most 60 files and 16 MiB; a signed release adds one `.asc` per file, for
80 files total, gated against the remaining Central quota before upload).

Maven Central receives final releases only, as one reactor deployment bundle
containing the five artifacts. Intermediate builds and snapshots are not
published to Central. Pull request builds are published as devkits to
GitHub Packages (see `docs/devkits.md`), and the manual **Package
artifacts** workflow keeps release-tag packages as downloadable run
artifacts for 90 days without publishing to any registry.

## Configure publishing

1. Verify the `io.github.watashi-00` namespace in the Central Portal. For GitHub
   namespace verification, create a temporary public repository named with the
   Verification Key displayed by the Portal, then request verification. Delete
   the temporary repository after Central confirms the namespace. Do not put
   the key in this repository or in Actions secrets.
2. Generate a Central Portal user token.
3. Create a GPG signing key and publish its public key to a supported keyserver.
4. Add these repository Actions secrets:
   - `CENTRAL_USERNAME`: the raw username from the Central Portal user token.
   - `CENTRAL_PASSWORD`: the raw password from the Central Portal user token.
   - `MAVEN_GPG_PRIVATE_KEY`: the ASCII-armored private signing key.
   - `MAVEN_GPG_PASSPHRASE`: the signing key's passphrase.

   The Portal's combined Base64 `username:password` value is not used. The GPG
   secrets come from the signing key, not from the Central Portal. Never put
   the private key in source control.
5. Create a GitHub Environment named `maven-central` and configure a required
   reviewer for jobs using it.

For npm publishing, create a GitHub Actions secret named `NPM_TOKEN` containing
an npm access token authorized to publish `@aither-runtime/sdk-js`. The token
is used only by the npm publish job; never put it in source control or workflow
files.

## Candidate hash binding, SBOM, and attestation

Publishing is bound to the exact bytes validated before the tag
(#347). The flow is: dispatch **Package artifacts** (or a Release dry
run) on the release commit, download the `aither-npm-packages` and
`aither-java-jars` run artifacts, validate those exact bytes in
AitherTest, then generate the candidate manifest over them:

```sh
python3 scripts/ci/release_gate.py candidate-manifest \
  --directory candidates --version X.Y.Z --commit <full-sha> \
  --output candidate-hashes.json
```

Dispatch **Release** on the release tag with `publish_release`
checked and the manifest JSON as `candidate_hashes`. The gate refuses
to publish without it; the npm job checks every tarball and the Java
job checks every main jar in the signed bundle against the manifest
before publishing anything, so a rebuild that diverges from the
validated bytes fails instead of shipping. Locally built candidates
will be rejected: native bytes differ from CI builds, which is the
binding working, not a bug. `allow_unbound_release` is the explicit
escape hatch and is recorded in the run summary. A GitHub Release
event alone carries no inputs, so it now fails at the gate; dispatch
the workflow with the manifest instead.

The assets step generates `aither-<version>.cdx.json`, a CycloneDX
SBOM over the exact registry bytes (declared direct dependencies and
bundled native binaries; transitive closure is resolved by consumers
from the registries), includes it in `SHA256SUMS.txt` and
`release-record.json`, and cosign-signs it with the other assets.
Java jars additionally carry a Sigstore provenance attestation made
over the exact main jars in the signed bundle before upload; verify
with `gh attestation verify <jar> --repo watashi-00/Aither`. npm
tarballs carry npm provenance and the Docker image is cosign-signed
by digest with its own SBOM.

Reproducibility, measured: npm tarballs pack byte-identically across
runs (tar timestamps and ownership are normalized by npm), and Java
jars pin `project.build.outputTimestamp` so entry timestamps do not
come from the build clock. Not reproducible, by nature: the native
binaries inside the artifacts (PE timestamps and checksums, macOS
ad-hoc signatures, ELF build-ids and embedded paths, cached
OpenSSL/Lua builds), GPG `.asc` signature timestamps (detached; jar
bytes are unchanged), the Central bundle zip container timestamps
(not published), and attestation/cosign bundles. That is why the
candidate binding compares hashes instead of assuming a rebuild
reproduces the validated bytes.

## Publish a release

For a full release, create the `vMAJOR.MINOR.PATCH` tag and dispatch
the **Release** workflow on it with the candidate manifest above
(or publish a GitHub Release and re-dispatch with the manifest; the
release event alone fails the candidate gate). Example tag `v0.3.0`,
on a commit whose `ci-gate` is green. The **Release**
workflow is the only entry point and runs one declared order:
CI gate on the exact commit, npm, Maven Central, Docker, GitHub Release
assets, lockfile regeneration, and the site rebuild verified to name the
new version. Nothing else triggers on the release or the tag, so registries,
assets, and the site cannot race. The `maven-central` environment approval
is required before the Java publish job uploads; it stages and signs the
exact deployment bundle, gates the signed file count and bytes against the
remaining Central quota inputs, and uploads that same zip as a
USER_MANAGED deployment. Press Publish in the Central Portal, then re-run
the Release workflow on the same tag: npm skips byte-identical packages,
Java skips a version already serving on Central, and assets, lockfiles,
and the site finish. The assets step verifies the registry bytes against
the SHA-256 hashes of the validated artifacts and attaches
`release-record.json` naming version, commit, and every artifact hash.
Check registry availability before creating the tag; published npm and
Maven versions cannot be overwritten, and a divergent already-published
npm tarball fails the run instead of being skipped.

To publish manually from the Actions interface, select the Java, npm, or Docker
publish workflow on the release tag ref and set `publish_release` to `true`.
Enter the package/image version as `MAJOR.MINOR.PATCH` without a `v` prefix
and the full commit SHA the tag points at as `release_commit`; the run fails
before publishing if either diverges from the tag or the `VERSION` file. Java publication still
requires approval in the `maven-central` environment. Select `all` to publish
the five Java artifacts in one deployment bundle, or `spring-only` to recover
a release where `aither-sdk` and `aither-service-client` were already
published; that scope bundles only the two Spring modules and resolves the
core and client of the same version from Maven Central. Check registry
availability first: published npm and Maven versions cannot be overwritten.

GitHub requires reusable workflows to be stored directly in
`.github/workflows`; subdirectories are unsupported. The CI entry point
is `ci.yml`, which calls one reusable workflow per layer:
`ci-runtime.yml` for the Lua and native C core, `ci-java.yml` and
`ci-js.yml` for the SDKs, and `ci-npm-package.yml` for npm packaging
validation. The small Java and npm `publish-*.yml` entry points call
the `publish-java-bundle.yml` and `publish-npm-packages.yml` workflows, which keeps
release concurrency and secret scoping at the entry point. Docker
publishing runs directly in `publish-docker.yml`.

## Pull request devkits

Same-repository pull requests publish devkits to GitHub Packages
through `devkits-pr.yml`; forks and Dependabot never publish. No
registry secret is involved: the publish job uses the workflow
`GITHUB_TOKEN` with `packages: write`. darwin-arm64 is not part of
pull request devkits, because CircleCI builds macOS on release tags
only. Retention is a maintainer workflow (`devkits-retention.yml`,
dry run by default); deletion uses the same `GITHUB_TOKEN` when this
repository has the admin role on the packages, or the optional
`DEVKIT_DELETE_PACKAGES_TOKEN` secret (classic token with
`delete:packages`) when configured. The full contract is in
`docs/devkits.md`.

For current requirements, see Sonatype's [namespace verification
guide](https://central.sonatype.org/register/namespace/),
[Maven publishing guide](https://central.sonatype.org/publish/publish-portal-maven/),
and [artifact requirements](https://central.sonatype.org/publish/requirements/).
