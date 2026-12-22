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

Pick the path for the area you are changing. SDK contributors do not need
the native toolchain: the devkit bootstrap stages the pinned native bundle
(see `devkit.json`; platforms in `native/platforms.json`) so only the host
language runtime is required.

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

  On linux-arm64 the bundle is a workflow artifact: the bootstrap uses the
  GitHub CLI (`gh auth login`) or accepts a local bundle path, because
  workflow artifacts are not public downloads.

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
checks. macOS jobs are the exception: they run only on release tags
(`v*.*.*` and `npm-v*`) and manual workflow dispatch, because hosted
macOS runners queue long enough to be cancelled before starting.
Publishing gates on a green macOS build inside the publish workflows, so no
darwin artifact ships without one on its release tag.

CI needs no secrets and only read permissions, so it runs unchanged in
forks. Publish workflows skip with a warning in a fork without the
registry secrets; upstream, missing secrets still fail the release.

## Issues

Use the [bug report form](https://github.com/watashi-00/Aither/issues/new?template=bug_report.yml)
for reproducible defects and the
[feature request form](https://github.com/watashi-00/Aither/issues/new?template=feature_request.yml)
for proposals. Include only information you are comfortable making public;
remove credentials, tokens, private data, and proprietary content from logs
before sharing them.
