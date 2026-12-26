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

To validate a release bundle without publishing, run the **Publish Java SDK and
Spring modules** or **Publish JavaScript SDK to npm** workflow with
`workflow_dispatch`, leaving `publish_release` unchecked (the default). That
is a dry run: it builds the Windows and Linux native bundles, packages and
smoke-tests the artifacts, and publishes nothing. The Docker workflow dry-runs
the same way (build only, no login, push, or overview update), the **Package
artifacts** workflow only ever keeps run artifacts, and **Attach published
packages to GitHub Release** takes a `dry_run` input that downloads and
checksums without uploading.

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
at most 48 files and 7 MiB; a signed release adds one `.asc` per file, for
64 files total).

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

## Publish a release

For an npm-only release, push a `npm-vMAJOR.MINOR.PATCH` tag, for example
`npm-v0.3.0`, after CI passes. This builds and validates the npm package, then
publishes it using `NPM_TOKEN`; it does not publish the Java artifacts or
Docker image. Check that the npm version is available before creating the tag;
published npm versions cannot be overwritten.

For a full release, publish a GitHub Release with a `vMAJOR.MINOR.PATCH` tag,
for example `v0.3.0`. The release workflows build and validate the packages
first. The `maven-central` environment approval is then required before the
Java publish job runs `mvn deploy`; the npm publish job uses `NPM_TOKEN`, and
the matching `v*.*.*` tag publishes the Docker image.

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
