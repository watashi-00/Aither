# Package distribution via Cloudflare R2

Aither packages are mirrored to a public Cloudflare R2 bucket. npm and
Maven Central remain the official channels for final releases; R2 is the
pre-release/package channel and carries intermediate Java builds, because
Maven Central receives final releases only and no `-SNAPSHOT` versions are
published there.

- Bucket: `aither-packages`
- Public base URL: https://packages.studiosync.com.br
- Index: https://packages.studiosync.com.br/index.json
- Object layout: `aither/<version>/<kind>/<file>`
  (for example `aither/0.6.0/java/aither-service-client-0.5.0.jar`,
  `aither/0.6.0/js/<tarball>`, `aither/0.6.0/native/linux-arm64/<bundle>`)

## Trust model

Trust comes from hashes pinned in this repository (`devkit.json`), not from
the mirror. Devkit scripts verify SHA-256 whenever a hash is pinned and
refuse a mismatched download. Always verify manually downloaded files
against `devkit.json` / `index.json` before installing them.

## Java artifacts from R2

While a Java version is not on Maven Central, download the JAR and POM from
R2 and install them into the local Maven repository:

```bash
base=https://packages.studiosync.com.br/aither/0.6.0/java
curl -fsSLO "$base/aither-service-client-0.5.0.jar"
curl -fsSLO "$base/aither-service-client-0.5.0.pom"
mvn install:install-file \
  -Dfile=aither-service-client-0.6.0.jar \
  -DpomFile=aither-service-client-0.6.0.pom
```

Then depend on that version as usual; Maven resolves it locally.

## Publishing to R2 (maintainers)

The `Package artifacts` workflow uploads its artifacts (npm tarball, Java
JARs/POMs, linux-arm64 native bundle) to R2 when these repository secrets
are configured; without them the upload job skips explicitly and the
workflow still succeeds:

- `R2_ACCESS_KEY_ID` — R2 API token access key (Object Read & Write,
  scoped to the `aither-packages` bucket)
- `R2_SECRET_ACCESS_KEY` — matching secret
- `R2_ENDPOINT` — `https://<account-id>.r2.cloudflarestorage.com`

Create the token in the Cloudflare dashboard under R2 -> Manage R2 API
Tokens, then add the three secrets in GitHub repository settings. After an
upload, pin the new objects and their SHA-256 in `devkit.json` in a reviewed
pull request; do not edit hashes without verifying the uploaded bytes.
