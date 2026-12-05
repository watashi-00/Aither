# Maven Central Publishing (Maintainers)

The Java SDK is published as `io.github.watashi-00:aither-sdk`. These are
maintainer-only steps; the public SDK README contains consumer installation and
usage instructions.

## Safe validation

The regular CI selects tests by changed paths. Runtime Lua changes run the Lua
runtime suite and Java SDK/JNI tests on Java 17, 21, and 25. Native changes run
the Lua suite and Java SDK/JNI tests; Java SDK changes run the Java tests. Changes
limited to documentation do not run the native build or test suites. Workflow
changes run all CI checks. CI does not run `mvn deploy` or submit a deployment
to Maven Central. Filters target source roots, so new files within those roots
are included automatically; a new source root or test suite needs a CI update.

To validate the complete release bundle before the MVP, run the **Publish Java
SDK** workflow with `workflow_dispatch`. It builds the Windows and Linux native
bundles, assembles and tests the JAR, but skips the publish job. Native build
artifacts exchanged between GitHub Actions jobs expire after one day.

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

## Publish a release

After the MVP is ready, publish a GitHub Release with a `vMAJOR.MINOR.PATCH`
tag, for example `v0.1.0`. The workflow builds and validates the package first.
The `maven-central` environment approval is then required before the publish
job runs `mvn deploy`. No CI or manual validation run publishes to Central.

For current requirements, see Sonatype's [namespace verification
guide](https://central.sonatype.org/register/namespace/),
[Maven publishing guide](https://central.sonatype.org/publish/publish-portal-maven/),
and [artifact requirements](https://central.sonatype.org/publish/requirements/).
