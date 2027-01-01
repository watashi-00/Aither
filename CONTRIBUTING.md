# Contributing to Aither

Thanks for your interest in improving Aither. The project is in early
development, so proposals that clarify a use case and keep the public APIs
focused are especially helpful.

## Before you start

- Read the [README](README.md) and the documentation relevant to your change.
- Search [existing issues](https://github.com/watashi-00/Aither/issues) and
  pull requests before opening a new one.
- For a substantial change or a public API change, open an issue first to agree
  on the behavior and scope.
- For security vulnerabilities, follow [SECURITY.md](SECURITY.md) instead of
  opening a public issue.

## Development setup

Contributing requires `git` configured with your identity and the GitHub
CLI (`gh`) authenticated (`gh auth login`). Branches, pull requests, and
workflow artifacts all go through GitHub, so both are declared
prerequisites rather than optional helpers.

Pick the path for the area you are changing. SDK contributors do not need
the native toolchain: the devkit bootstrap stages the published native
bundle for the version in `VERSION` (platforms in
`native/platforms.json`), so the host language runtime is the only other
requirement.

- **JavaScript SDK** (`sdks/aither-js/`): Node.js 22+ only.

  ```bash
  bash ./scripts/devkit-js.sh
  cd sdks/aither-js && npm ci && npm test
  ```

  ```powershell
  .\scripts\devkit-js.ps1
  cd sdks\aither-js; npm ci; npm test
  ```

- **Java SDK** (`sdks/aither-java/`): JDK 17+ and Maven only.

  ```bash
  bash ./scripts/devkit-java.sh
  mvn -f sdks/aither-java/runtime/pom.xml test
  ```

  ```powershell
  .\scripts\devkit-java.ps1
  mvn -f sdks\aither-java\runtime\pom.xml test
  ```

- **Lua/C core** (`src/`, `native/`): the full toolchain in
  [docs/BUILDING.md](docs/BUILDING.md) (CMake, Ninja, C compiler, Lua 5.5,
  OpenSSL). The C shim changes rarely; SDK work should not need it.

The repository also provides full-suite scripts:

```powershell
.\scripts\test-all.ps1
```

```bash
bash ./scripts/test-all.sh
```

These scripts build the native runtime and bindings and run the applicable
runtime, service, and SDK integration tests. The first run may download
dependencies and requires network access. The scripts recreate selected
generated build directories; see the README for details.

The full-suite scripts do not run the JavaScript quickstart or its web UI.
Validate those separately with Node.js:

```powershell
npm ci --prefix examples\quickstart\javascript
npm run check --prefix examples\quickstart\javascript
npm ci --prefix examples\quickstart\web
npm run check --prefix examples\quickstart\web
```

```bash
npm ci --prefix examples/quickstart/javascript
npm run check --prefix examples/quickstart/javascript
npm ci --prefix examples/quickstart/web
npm run check --prefix examples/quickstart/web
```

The JavaScript SDK has separate native build prerequisites and runtime
validation instructions in its
[build-from-source guide](sdks/aither-js/README.md#build-from-source).

For a focused change, run the smallest relevant test as well as any
documentation checks that apply. Do not include generated build output,
credentials, model data, or benchmark results in a change.

## Pull requests

1. Keep changes focused and follow existing naming, formatting, and API
   patterns.
2. Add or update tests for behavior the change introduces or fixes.
3. Update directly related documentation and examples.
4. Run the relevant tests and report the exact commands and results in the PR.
5. Explain compatibility or operational impacts, and link related issues.

The CI suite runs on pull requests from the single `ci.yml` entry point.
Each layer proves only what it owns and runs in parallel where possible:
`ci-runtime.yml` for the Lua and native C core, `ci-java.yml` and
`ci-js.yml` for the SDKs against the native artifacts, and
`ci-npm-package.yml` for the packed npm tarballs. A failure in one layer
does not skip the others, and the `ci-gate` job is the single required
check. A green local run is useful but does not replace the required CI
checks. macOS never runs on GitHub-hosted runners: they queue long
enough to be cancelled before starting, which blocked releases without
testing any code.

Merging does not rerun the suite: when the merge commit tree is
identical to the pull request head tree and that head has a green
`ci-gate`, the push to `main` skips every layer and only the gate
reports. A merge that combined new content, a direct push, a squash or
rebase merge, or a change to dependency cache inputs runs the
path-filtered suite on `main` as usual, which also reseeds the
default-branch caches. Release tags always run the full suite.

CI needs no secrets and only read permissions, so it runs unchanged in
forks. Publish workflows skip with a warning in a fork without the
registry secrets; upstream, missing secrets still fail the release.

Pull requests from branches in this repository also publish devkits:
the native bundles of the pull request head, versioned by pull
request and commit, in GitHub Packages for download through
aither-cli. Fork pull requests do not publish. See
[docs/devkits.md](docs/devkits.md) for the catalog, the version and
metadata contract, why darwin-arm64 is absent from pull request
builds, and the retention policy.

## Dependency updates

Dependabot (`.github/dependabot.yml`) checks GitHub Actions, Maven
and npm weekly, staggered across Monday to Wednesday so the three
ecosystems never land on the same day. Minor and patch updates are
grouped, major updates get their own pull requests, and a seven day
cooldown keeps a version from being adopted the week it publishes.
Maven updates group by dependency name across the module POMs, since
the same dependency is pinned in several of them; npm batches per
directory, since its dependencies barely overlap. Nothing
auto-merges: a Dependabot pull request runs the same `ci-gate` as
any other and waits for review like any other.

Aither's own packages are excluded because their versions derive
from `VERSION` through `scripts/sync-version.py`.
`benchmarks/differential` is excluded on purpose: it pins the
competitor versions the published comparison was measured against,
and moving those pins means re-measuring, not routine maintenance.

## Release pipeline

Releases are split across two systems. CircleCI builds and tests
macOS arm64; GitHub Actions builds the other platforms and publishes
every registry. The boundary is one checksummed artifact:

1. A release tag (`vX.Y.Z` or `npm-vX.Y.Z`) triggers the CircleCI
   workflow in `.circleci/config.yml`, and nothing else does: no
   branch or pull request runs there. Its jobs build and test the
   native core (`macos-runtime`), package the Java modules and run
   the JNI smoke test (`macos-java`), then build and smoke-test the
   darwin-arm64 npm prebuild (`macos-js`), all through
   `scripts/ci/macos-release.sh`. The last job stores
   `aither-darwin-arm64.tar.gz` plus its SHA-256 file as CircleCI
   artifacts. The tarball carries a manifest with the tag and commit
   and a `SHA256SUMS.txt` over every staged file.
2. The publish workflows call `fetch-darwin-artifact.yml`, which runs
   `scripts/ci/fetch_circleci_darwin.py`: wait for the CircleCI
   `macos-js` job of the exact tag and commit, download the artifact,
   verify the outer checksum, the manifest, and every inner checksum,
   then re-upload the staged trees as the `npm-prebuild-darwin-arm64`
   and `native-macos-aarch64` workflow artifacts the packaging jobs
   already consume. A missing, failed, or mismatched CircleCI build
   fails the publish. No darwin binary ships without a green macOS
   build on its release tag.
3. Manual publish or packaging runs pass `darwin_tag` naming the
   release tag CircleCI built; darwin is never built on demand.

Publish jobs run behind protected environments with a required
reviewer (`maven-central` for Maven Central, `npm` for npm), so the
registry secrets are only exposed after approval. Release builds
restore dependency caches only under release-only cache keys and
verify the restored tree against the SHA-256 content manifest the
previous release recorded inside it (`scripts/ci/cache_manifest.py`)
before reuse; the Docker publish job and the Maven publish job
restore no cache at all. Third-party actions are pinned by commit
SHA with a version comment and third-party build images by digest;
Dependabot proposes the bumps.

## Verifying release artifacts

Decision (#185): published artifacts are signed or attested per
channel, with the mechanism each registry supports natively. There
is no long-lived cosign key; GitHub Actions OIDC identities are the
signers where cosign is used. The R2 package channel named in the
original #185 scope no longer exists in the release path and is out
of scope. This matrix is the signing contract; a channel not listed
here is not a published channel.

| Artifact | Mechanism | Identity constraint |
| --- | --- | --- |
| npm tarballs (`@aither-runtime/*`) | Sigstore provenance attestation | npmjs.com attestation names this repository, the release commit, and the publish workflow run |
| Java jars (Maven Central) | Project GPG signatures, as Central requires; the same jar bytes on the GitHub Release also carry a cosign bundle | GPG key published for `io.github.watashi-00`; cosign bundle identity below |
| Docker image (`watashi00/aither`) | Cosign keyless signature by digest, plus SBOM and build provenance | `publish-docker.yml` workflow identity, GitHub Actions OIDC issuer |
| GitHub Release assets, `SHA256SUMS.txt` included | Cosign keyless bundle next to every asset (`<asset>.cosign.bundle`) | `release-assets.yml` workflow identity, GitHub Actions OIDC issuer |

The npm tarballs and Java jars are not additionally cosign-signed
inside their registries: npm provenance and Central GPG are the
registry-native proofs, and the byte-identical copies on the GitHub
Release carry cosign bundles for anyone who wants a Sigstore check
on the exact file. That combination is what "sign published
artifacts" means for this project; it is a recorded decision, not
an oversight.

npm packages publish with provenance. Verify an installed tree with
`npm audit signatures`, or inspect the attestation on the package
page at npmjs.com, which names the source repository, commit, and
workflow run.

The Docker image is signed by digest. Verify the digest you pulled:

```sh
cosign verify watashi00/aither@sha256:<digest> \
  --certificate-identity-regexp \
    'https://github.com/watashi-00/Aither/.github/workflows/publish-docker.yml@.*' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Each GitHub Release asset, `SHA256SUMS.txt` included, ships a
`<asset>.cosign.bundle` next to it:

```sh
cosign verify-blob <asset> --bundle <asset>.cosign.bundle \
  --certificate-identity-regexp \
    'https://github.com/watashi-00/Aither/.github/workflows/release-assets.yml@.*' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
sha256sum --check SHA256SUMS.txt
```

Java artifacts on Maven Central carry the project's GPG signatures,
as Central requires. Verify a downloaded jar against the signed
checksum list first, then its cosign bundle:

```sh
grep 'aither-sdk-<version>.jar' SHA256SUMS.txt | sha256sum --check -
cosign verify-blob aither-sdk-<version>.jar \
  --bundle aither-sdk-<version>.jar.cosign.bundle \
  --certificate-identity-regexp \
    'https://github.com/watashi-00/Aither/.github/workflows/release-assets.yml@.*' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Negative test: a tampered artifact must fail verification. Copy a
downloaded asset, append one byte, and re-run both checks against
the copy; `sha256sum --check` reports `FAILED` with a nonzero exit,
and `cosign verify-blob` rejects the copy because its digest no
longer matches the signed bundle. The checksum half of this
negative test runs in CI as
`scripts/ci/test_artifact_verification.py`; the cosign half needs a
real bundle and transparency-log access, so run it by hand against
a published release when changing this flow.

The native binaries inside the npm tarballs
and jars are ad-hoc signed on macOS and unsigned on Windows; see
#365, which tracks Developer ID notarization and Authenticode
signing; both wait on signing credentials the project does not
hold yet.

One-time setup, maintainer only: enable the project in CircleCI
(Projects, Aither, Set up, use the `.circleci/config.yml` in the repo,
branch `main`), create a CircleCI project API token with Read Only
scope, and store it as the `CIRCLECI_TOKEN` GitHub Actions secret.
That token only reads job status and artifacts for this project.
CircleCI needs no registry secrets and publishes nothing.

## Issues

Use the [bug report form](https://github.com/watashi-00/Aither/issues/new?template=bug_report.yml)
for reproducible defects and the
[feature request form](https://github.com/watashi-00/Aither/issues/new?template=feature_request.yml)
for proposals. Include only information you are comfortable making public;
remove credentials, tokens, private data, and proprietary content from logs
before sharing them.
