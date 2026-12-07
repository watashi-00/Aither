# Artifact Publishing (Maintainers)

The Java core and service-client artifacts are published as
`io.github.watashi-00:aither-sdk` and `aither-service-client`. The Spring Boot
and Spring AI modules are present in source but were not published to Maven
Central with version `0.2.0`. The JavaScript/TypeScript SDK is published as
`@aither-runtime/sdk-js`. Publishing is a maintainer-only operation; public SDK
READMEs contain consumer installation and usage instructions.

## Safe validation

The SDK orchestrator selects reusable workflows by changed paths. Changes to
the runtime core, native code, tests, or CI workflows run the complete runtime
suite and every SDK workflow. The runtime suite covers Linux and Windows; Java
also runs on JDK 17, 21, and 25, while JavaScript runs on Node.js 22/24 and Bun
on Linux and Windows. Java-only and JavaScript-only changes run their
respective SDK workflow on both operating systems. Documentation-only changes
do not run build or test suites. CI does not run `mvn deploy` or submit a
deployment to Maven Central. Java and JavaScript examples follow their SDK
workflow; standalone examples do not trigger the full core suite. Filters
target source roots, so new files within those roots are included automatically;
a new source root or test suite needs a CI update.

To validate a release bundle without publishing, run the **Publish Java SDK and
Spring modules** or **Publish JavaScript SDK to npm** workflow with
`workflow_dispatch`. They build the Windows and Linux native bundles, package
and smoke-test the artifacts. Native build artifacts exchanged between GitHub
Actions jobs expire after one day.
The Java validation job also compiles both Spring example applications; the
Maven deploy order is `aither-sdk`, `aither-service-client`,
`aither-spring-boot-starter`, then `aither-spring-ai`.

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
`npm-v0.2.0`, after CI passes. This builds and validates the npm package, then
publishes it using `NPM_TOKEN`; it does not publish the Java artifacts or
Docker image. Check that the npm version is available before creating the tag;
published npm versions cannot be overwritten.

For a full release, publish a GitHub Release with a `vMAJOR.MINOR.PATCH` tag,
for example `v0.1.0`. The release workflows build and validate the packages
first. The `maven-central` environment approval is then required before the
Java publish job runs `mvn deploy`; the npm publish job uses `NPM_TOKEN`, and
the matching `v*.*.*` tag publishes the Docker image.

GitHub requires reusable workflows to be stored directly in
`.github/workflows`; subdirectories are unsupported. The orchestrator calls
`sdk-aither-java.yaml` and `sdk-aither-js.yaml`, while the small
`publish-*.yml` entry points call the corresponding `reusable-publish-*.yml`
files.

For current requirements, see Sonatype's [namespace verification
guide](https://central.sonatype.org/register/namespace/),
[Maven publishing guide](https://central.sonatype.org/publish/publish-portal-maven/),
and [artifact requirements](https://central.sonatype.org/publish/requirements/).
