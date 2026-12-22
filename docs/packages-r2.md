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
  (for example `aither/0.7.0/java/aither-service-client-0.5.0.jar`,
  `aither/0.7.0/js/<tarball>`)

## Trust model

The mirror is a convenience channel, not a trust root. npm and Maven
Central remain the official channels and carry their own artifact
integrity; the devkit bootstraps download from those registries, never
from R2. Files fetched from R2 by hand are not verified by any script in
this repository, so treat a manual R2 download as unverified bytes and
prefer the registry artifact or a workflow artifact whenever one exists.

## Java artifacts from R2

While a Java version is not on Maven Central, download the JAR and POM from
R2 and install them into the local Maven repository:

```bash
base=https://packages.studiosync.com.br/aither/0.7.0/java
curl -fsSLO "$base/aither-service-client-0.7.0.jar"
curl -fsSLO "$base/aither-service-client-0.7.0.pom"
mvn install:install-file \
  -Dfile=aither-service-client-0.7.0.jar \
  -DpomFile=aither-service-client-0.7.0.pom
```

Then depend on that version as usual; Maven resolves it locally.

## Publishing to R2 (maintainers)

The `Package artifacts` workflow uploads its artifacts (npm tarball, Java
JARs/POMs) to R2 when these repository secrets
are configured; without them the upload job skips explicitly and the
workflow still succeeds:

- `R2_ACCESS_KEY_ID` — R2 API token access key (Object Read & Write,
  scoped to the `aither-packages` bucket)
- `R2_SECRET_ACCESS_KEY` — matching secret
- `R2_ENDPOINT` — `https://<account-id>.r2.cloudflarestorage.com`

Create the token in the Cloudflare dashboard under R2 -> Manage R2 API
Tokens, then add the three secrets in GitHub repository settings. The
upload job prints the SHA-256 of every object it uploads in the workflow
log; that log is the record, there is no hash file to maintain by hand.
