# Pull request devkits

Pull request builds are published as development kits (devkits) to
GitHub Packages, so a reviewer can download the exact native bundles
a pull request produced without building them locally. A devkit is
unmerged code. The `aither-cli` devkit commands show the pull
request, author, and commit before downloading, verify the package
checksum and the metadata embedded in the artifact, and record the
verified SHA-256 next to the downloaded file.

Release packages are unchanged: the JavaScript SDK still publishes to
npm and the Java SDK to Maven Central, with darwin-arm64 built by
CircleCI on release tags. Devkits replace the former R2 package
channel for intermediate builds.

## Catalog

| Id | Package type | Package | Pull request builds |
| --- | --- | --- | --- |
| `js-linux-x64` | npm | `@watashi-00/aither-devkit-js-linux-x64` | published |
| `js-linux-arm64` | npm | `@watashi-00/aither-devkit-js-linux-arm64` | published |
| `js-win32-x64` | npm | `@watashi-00/aither-devkit-js-win32-x64` | published |
| `js-darwin-arm64` | npm | `@watashi-00/aither-devkit-js-darwin-arm64` | not published, see below |
| `java` | Maven | `io.github.watashi-00:aither-devkit-java` | published, without macOS natives |

Each JavaScript devkit carries one platform native bundle, the same
`prebuilds/` tree the release platform package ships. The Java devkit
is the `aither-sdk` jar from the Java bundle build, carrying the
native bundle of every platform the pull request build produced.

## Why darwin-arm64 is not published for pull requests

macOS arm64 is built by CircleCI on release tags only
(`.circleci/config.yml` ignores every branch), because GitHub-hosted
macOS runners queue long enough to be cancelled before starting and
the CircleCI free allowance only pays for releases. The fetch script
that brings the darwin artifact back into GitHub Actions is keyed by
release tag and commit, and `scripts/ci/macos-release.sh` refuses to
package without a release tag. No darwin binary ships without a green
macOS build, so a pull request build has no proven darwin artifact
to publish.

Pull request devkits therefore publish four of the five catalog
entries. `js-darwin-arm64` is absent, and the Java devkit jar has no
`META-INF/aither/native/macos-aarch64/` bundle. The packaging script
reports both facts in its manifest and the workflow summary instead
of silently shipping an incomplete catalog. Release packages still
include darwin-arm64 through the CircleCI tag pipeline.

## Version contract

Every devkit of one pull request build uses one version:

```text
<base-version>-pr.<pull-request>.<short-commit>
```

The base version comes from `VERSION` at the pull request head. The
short commit is the first 12 hexadecimal characters of the head
commit. Builds are made from the head commit tree, not the merge
commit GitHub synthesizes for `pull_request` runs, so the version
names the exact code inside the artifacts.

## Embedded metadata

Every artifact embeds the same metadata shape:

```json
{
  "id": "js-linux-x64",
  "kind": "js",
  "platform": "linux-x64",
  "base_version": "<base-version>",
  "pr_number": 273,
  "commit": "<full head commit>",
  "author": "<pull request author login>"
}
```

npm devkits carry it as `aitherDevkit` in `package/package.json`.
The Java devkit carries it as `aither-devkit.json` at the jar root
and omits `platform`, since one jar carries every built platform.
The CLI rejects an artifact whose embedded id, kind, platform, base
version, pull request, commit, or author does not match the selected
package version.

## Checksums

npm downloads use the registry `dist.integrity` value. The Java
devkit publishes a `.sha256` sidecar next to the jar:

```text
aither-devkit-java-<version>.jar
aither-devkit-java-<version>.jar.sha256
aither-devkit-java-<version>.pom
```

The sidecar contains the lowercase SHA-256 hex digest followed by
whitespace and the file name. It is uploaded last, so its presence in
the registry means the jar and POM already landed.

## Publishing workflow

`.github/workflows/devkits-pr.yml` runs on `pull_request` events
(`opened`, `synchronize`, `reopened`) for branches in this
repository only. Fork pull requests never publish: they must not
receive a token with `packages: write`, and GitHub would downgrade
it anyway. Dependabot pull requests are skipped for the same reason.

The workflow reuses the existing packaging builds:

- `ci-js.yml` with `package_prebuilds: true` stages the Linux x64,
  Linux arm64, and Windows x64 npm prebuilds;
- `publish-java-bundle.yml` with `publish_release: false` and
  `include_darwin: false` builds the Java native bundles and the
  `aither-sdk` jar;
- `sdks/aither-js/scripts/prepare-package.js` validates the staged
  platform trees;
- `scripts/devkits/package_devkits.py` renames the artifacts to the
  devkit catalog, embeds the metadata, generates the POM and
  checksum sidecar, and verifies the packaged directory against the
  contract before anything is uploaded;
- `scripts/devkits/publish_devkits.py` publishes to GitHub Packages
  with the workflow `GITHUB_TOKEN` (`packages: write` on the publish
  job only) and verifies each version is served by the registry
  afterwards.

Publishing is idempotent per version: a re-run for the same head
commit finds the versions already in the registry and skips them
instead of failing on a version conflict. A new head commit
publishes a new version.

GitHub Packages requires authentication even for public packages.
Downloading devkits needs a token with `read:packages`, which the
CLI reads from `GH_TOKEN`, then `GITHUB_TOKEN`, then the configured
`gh` account. Configured `git` and `gh` are declared development
prerequisites (see `CONTRIBUTING.md`).

## Retention policy

Package versions are not kept forever:

- keep the newest build per devkit for an open pull request;
- delete a superseded build 7 days after a newer build of the same
  devkit and pull request exists;
- delete the last build of a closed or merged pull request 14 days
  after it was published;
- never treat a release version as a pull request devkit;
- keep versions whose pull request state cannot be read, rather than
  deleting on missing evidence.

`.github/workflows/devkits-retention.yml` runs
`scripts/devkits/retention.py`. The scheduled run and the default
manual run are dry runs that only list candidates. Deletion happens
only when a maintainer dispatches the workflow with `dry_run`
unchecked. Deletion uses the workflow `GITHUB_TOKEN` with
`packages: write`, which works when this repository has the admin
role on the packages, granted by default to the repository whose
workflow published them. If that role is ever missing, set the
`DEVKIT_DELETE_PACKAGES_TOKEN` repository secret to a classic
personal access token with `delete:packages` and the workflow will
prefer it. GitHub limits deletion of public package versions with
many downloads and keeps a 30 day restore window.

## Local verification

The packaging, publishing, and retention logic is plain Python with
unit tests:

```bash
python3 -m unittest discover -s scripts/devkits -p 'test_*.py'
```

To package devkits from already staged platform directories and a
built `aither-sdk` jar without publishing:

```bash
python3 scripts/devkits/package_devkits.py \
  --base-version "$(cat VERSION)" \
  --pr-number 273 \
  --commit "$(git rev-parse HEAD)" \
  --author watashi-00 \
  --js-platform linux-x64=sdks/aither-js/platforms/linux-x64 \
  --js-platform linux-arm64=sdks/aither-js/platforms/linux-arm64 \
  --js-platform win32-x64=sdks/aither-js/platforms/win32-x64 \
  --java-jar path/to/aither-sdk.jar \
  --license LICENSE \
  --lua-license LUA-LICENSE.txt \
  --out /tmp/aither-devkits
python3 scripts/devkits/publish_devkits.py --dir /tmp/aither-devkits --dry-run
```
