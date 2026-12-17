# Aither — Repository Instructions

## Project

Aither is an embeddable AI Runtime for host applications. The shared Runtime is implemented in Lua, with native C transport and a generic C ABI. Java and JavaScript/TypeScript SDKs expose host-language APIs; a standalone HTTP service exposes a narrower remote interface.

Aither connects applications to local or hosted model providers. It does not load model weights, perform inference, or replace the model server. The host application selects providers, models, credentials, and storage.

## Architecture

- `src/aither/`: shared Lua Runtime, provider adapters, protocol handling, extensions, retrieval, persistence, and standalone service.
  - `core/runtime/`: Runtime lifecycle, provider resolution, registries, and public Runtime operations.
  - `core/chat/`: chat contracts, streaming, tool loop, and hooks.
  - `core/agents/`: resident Aitherons and their conversation state.
  - `core/extensions/`: extension loading and extension sources.
  - `providers/`: built-in provider and storage adapters.
  - `service/`: standalone HTTP service and route handlers.
  - `transport/` and `protocols/`: native transport integration and protocol handling.
- `native/`: C transport, Lua native modules, and the generic C Shim. Native interfaces are shared infrastructure, not a second typed SDK.
- `sdks/aither-java/`: Java Runtime/JNI SDK, service client, Spring Boot starter, and Spring AI integration.
- `sdks/aither-js/`: JavaScript Runtime API, TypeScript declarations, Node-API bridge, and native addon.
- `examples/`: runnable examples and quickstarts.
- `tests/`: Lua Runtime and service tests, integration tests, and fixtures. Native and SDK-specific tests also live beside their implementations.
- `docs/`: architecture and public contracts. Treat the relevant guide as the detailed source for a subsystem.

## Architectural invariants

- The Lua Runtime owns shared runtime semantics. Java and JavaScript SDKs adapt those semantics; do not independently reimplement provider, tool-loop, persistence, or retrieval behavior in an SDK when the shared Runtime is the correct owner.
- Keep provider capabilities independent: `chat`, `embedding`, `vector_store`, and `session_store`. A `VectorStore` stores retrieval documents and vectors; a `SessionStore` stores Aitheron conversation history. Configuring one does not configure the other.
- An Aitheron is a resident logical actor with its own instructions and optional conversation state. It is not an OS thread, Lua state, model instance, or provider session.
- A Lua state has one owner thread. Native I/O workers must not access Lua state or mutate Runtime/Aitheron state; they perform transport work and report results back to the owner thread.
- Host-owned tools execute in the host language through the SDK integration. Preserve the Runtime tool-loop contract and the host-tool request/result dispatch path; do not add a separate tool-calling implementation in each SDK.
- Tool access is explicitly allowlisted. Do not make registered tools implicitly available merely because they exist.
- Lua extensions are trusted executable code, not a sandbox or security boundary. Do not describe or treat extension isolation as process isolation.
- The standalone HTTP service is a distinct, narrower API surface. Do not assume every embedded Runtime operation is exposed over HTTP.
- Unsupported provider capabilities or operations should remain explicit failures. Do not silently substitute empty results or silently change provider behavior.

## Implementation guidance

- Read the existing implementation and the relevant contract before changing a subsystem. Prefer extending its established abstractions over introducing parallel registries, lifecycle systems, message formats, or adapter interfaces.
- Keep cross-language behavior aligned. When changing a shared Runtime contract, inspect its Java, JavaScript/TypeScript, C Shim, and HTTP exposure as applicable. Do not claim SDK or HTTP parity unless that surface actually exposes the capability.
- Treat public surfaces independently: Lua API, Java API, JavaScript API, C ABI, HTTP API, and extension manifest API have distinct contracts and compatibility boundaries. A package version does not automatically version the other surfaces.
- Java public API belongs under `io.aither.sdk.*`; `io.aither.sdk.internal.*` is implementation detail. Preserve the JNI ownership and value-conversion boundary.
- JavaScript runtime implementation is in `sdks/aither-js/sdk-js/`; public TypeScript declarations are in `sdks/aither-js/sdk-ts/`. Keep declarations consistent with the JavaScript implementation. The package uses ECMAScript modules.
- Keep native code compatible with the project's C99 build. Preserve the rule that native worker threads never call into Lua.
- When changing provider behavior, check the provider contract, registration/catalog, capability declarations, conformance tests, and provider documentation. Provider-specific options and capabilities must not be assumed to be universal.
- When changing extension behavior, preserve manifest API compatibility, dependency ordering, lifecycle behavior, and the documented trusted-code model.
- Add or update tests at the layer that owns the behavior. For shared behavior, include relevant SDK or integration coverage rather than testing only a wrapper.
- Update the specific public documentation when a public contract, supported capability, configuration option, or operational requirement changes. Do not duplicate entire subsystem guides in this file.
- Follow the existing naming, formatting, error, and API patterns in the affected language. Avoid unrelated refactors and unnecessary production dependencies.
- Never commit credentials, provider keys, private data, model files, generated build output, or local benchmark results.

## Git workflow: branches, commits, and pull requests

- Work on a focused branch; do not commit directly to `main`. Target `main` unless the work is intentionally stacked on another pull request. For a stacked PR, target its parent branch and state that relationship in the PR description.
- Name branches with a short, lowercase, kebab-case scope and a prefix matching the work: `feat/`, `fix/`, `docs/`, `refactor/`, `test/`, or `ci/`. Follow existing repository patterns such as `feat/host-owned-tools` and `fix/onboarding-gaps`. Avoid issue titles or long descriptions as branch names.
- Keep one coherent task or tightly related change set per branch and PR. Split unrelated features, cleanup, formatting, and refactoring into separate changes. Do not bundle unrelated work simply because it touches the same subsystem.
- Keep commits small, focused, and independently understandable. Each commit should represent one logical step and contain only the files needed for that step. Avoid commits that change hundreds or thousands of unrelated lines, mass-format files, or mix implementation, generated output, and unrelated cleanup. Large changes are acceptable only when the feature genuinely requires them; split them into coherent commits and explain the scope in the PR.
- Use a single-line commit subject with the repository's established type-and-scope style: `<type>(<scope>): <contextual description>`. Existing examples include `feat(runtime): ...`, `feat(java): ...`, `fix(onboarding): ...`, `docs: ...`, and `ci: ...`. Choose a truthful type and a scope that identifies the affected area.
- The commit subject must describe what changed in context, not use vague messages such as `updates`, `changes`, `fix stuff`, or `final`. Keep the subject concise and on one line; do not add a multi-paragraph commit body. Do not use a commit message to claim an issue is complete unless the associated work actually completes it.
- Before committing, inspect `git status`, `git diff --stat`, and the staged diff (`git diff --cached`) to ensure the commit contains only the intended change. Stage specific paths rather than blindly staging the entire working tree when unrelated changes may exist.
- Open a PR for the focused branch and preserve the repository's `.github/PULL_REQUEST_TEMPLATE.md` sections: Summary, Related issue, Validation, and Compatibility or operational impact. Use a concise title consistent with the commit style, for example `feat(tools): add host-owned tool dispatch`.
- In every PR, explicitly list the issue or issues addressed in the **Related issue** section. Use `Closes #<number>` (or `Fixes #<number>` / `Resolves #<number>`) only when the PR fully implements and closes that issue. If the work is partial or merely related, write `Related to #<number>` and do not imply completion. If no issue applies, state `None` rather than inventing an issue.
- If a PR fully completes multiple issues, list each closing reference. Verify the issue numbers and confirm that the described work satisfies the issue's scope and acceptance criteria before marking it as closed. Do not close an umbrella issue when only one part is implemented.
- GitHub closing keywords in a PR description automatically close linked issues when the PR is merged into the repository's default branch. For stacked PRs targeting a non-default branch, use `Related to #<number>` in the intermediate PR; put the closing keyword on the final PR targeting `main` when the issue is actually complete.
- The PR summary should explain the motivation and the coherent changes made. Validation must list the relevant commands actually run and their outcomes; do not claim tests passed if they were not executed. Mention compatibility, configuration, migration, or deployment impact, or explicitly write `None`.
- Keep the PR diff reviewable. Remove generated files, build output, credentials, unrelated changes, and accidental formatting churn. If a large diff is unavoidable, explain why and organize the commits so reviewers can follow the implementation.

## Build and verification

Run commands from the repository root unless stated otherwise.

Full repository validation:

- Windows: `.\scripts\test-all.ps1`
- Linux: `bash ./scripts/test-all.sh`

The full-suite scripts build the native Runtime and Java/JNI libraries, run native, Lua, service and integration tests, build benchmark hosts, and test the Java quickstart. They may download dependencies on the first run. They remove and recreate selected generated directories, including `build/native`, `build/embedding-benchmark`, and the Java Runtime Maven `target` directory. Check the script and `docs/BUILDING.md` before running it in a workspace containing local build artifacts.

Focused SDK checks:

- JavaScript SDK: from `sdks/aither-js/`, run `npm ci` and `npm run test:all`.
- Building the JavaScript native addon: from `sdks/aither-js/`, run `npm run build:native`. This requires the native build prerequisites; see the SDK build guide.
- Java SDK packaging and tests are included in the full-suite script through `sdks/aither-java/build/pom.xml`.
- JavaScript quickstart: `npm ci --prefix examples/quickstart/javascript` then `npm run check --prefix examples/quickstart/javascript`.
- Web quickstart: `npm ci --prefix examples/quickstart/web` then `npm run check --prefix examples/quickstart/web`.

The repository test scripts and `docs/BUILDING.md` are authoritative for platform prerequisites and setup. The full native build requires Lua 5.5+, OpenSSL 1.1.1+, CMake, Ninja, and a C99-capable toolchain. The full repository suite also uses JDK 17+, Maven, and Python 3. The JavaScript SDK requires Node.js 22+.

## Source-of-truth documentation

- `docs/sdk-contract.md`: public surfaces, capability coverage, events, lifecycle, and compatibility boundaries.
- `docs/providers.md`: built-in and custom provider contracts.
- `docs/retrieval.md`: VectorStore and retrieval contract.
- `docs/persistence.md`: SessionStore, VectorStore persistence, and outbox semantics.
- `docs/context-budget.md`: Aitheron context budget, token counting, and counter registration.
- `docs/extensions.md`: extension manifests, loading, lifecycle, and trust model.
- `docs/concurrency.md`: owner-thread model, scheduler, worker pool, limits, and scale claims.
- `docs/service.md`: standalone HTTP API, deployment, authentication, and networking constraints.
- `docs/native-transport.md`: native transport and C Shim.
- `docs/BUILDING.md` and `CONTRIBUTING.md`: development setup and repository contribution guidance.

When documentation and implementation appear inconsistent, verify the current code and tests, then update the stale contract as part of the change. Do not assume a roadmap item or an issue description is already implemented.
