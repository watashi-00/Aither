#!/usr/bin/env python3
"""Compile the Java examples in the guides against the built SDK.

The frozen API and the documented API must be the same API (#356), so
every fenced java block in the Java guide and the subsystem guides is
extracted and compiled in CI. A block that is deliberately a fragment
(a generated type the reader's build produces, a partial class) is
marked with a `no-compile` info string and counted in the output, so
skipping is explicit and reviewable instead of silent.

Statement blocks are wrapped in a harness class whose fields declare
the values the guides assume from earlier snippets (runtime, client,
and friends). Blocks that declare a top-level type compile as their
own compilation unit.

Usage:
    python3 scripts/check-java-guides.py --classpath <javac classpath>
"""

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
GUIDES = [
    "sdks/aither-java/README.md",
    "docs/extensions.md",
    "docs/retrieval.md",
    "docs/testing.md",
    "docs/sdk-contract.md",
    "docs/observability.md",
    "docs/persistence.md",
    "docs/providers.md",
    "docs/service.md",
    "docs/concurrency.md",
    "docs/context-budget.md",
    "examples/quickstart/java/README.md",
]

FENCE = re.compile(r"^```java([^\n]*)\n(.*?)^```", re.MULTILINE | re.DOTALL)
IMPORT = re.compile(r"^import\s+[\w.*]+;\s*$", re.MULTILINE)
TOP_LEVEL_TYPE = re.compile(
    r"^(?:public\s+)?(?:final\s+|abstract\s+)?"
    r"(?:class|interface|record|enum)\s+\w+",
    re.MULTILINE,
)

PRELUDE_IMPORTS = [
    "import io.aither.sdk.chat.*;",
    "import io.aither.sdk.client.AitherClient;",
    "import io.aither.sdk.embedding.*;",
    "import io.aither.sdk.error.*;",
    "import io.aither.sdk.retrieval.*;",
    "import io.aither.sdk.runtime.*;",
    "import io.aither.sdk.testing.FakeProvider;",
    "import java.nio.file.Path;",
    "import java.time.Duration;",
    "import java.util.*;",
    "import java.util.concurrent.CompletableFuture;",
]

PRELUDE_FIELDS = """
    AitherRuntime runtime;
    AitherClient client;
    Aitheron aitheron;
    ChatResponse response;
    AgentRunResult result;
    List<ChatMessage> messages;
    ChatOptions options;
    String sessionId;
    long id;
"""


def extract_blocks():
    blocks = []
    for guide in GUIDES:
        path = ROOT / guide
        if not path.is_file():
            continue
        text = path.read_text()
        for index, match in enumerate(FENCE.finditer(text)):
            info = match.group(1).strip()
            line = text[: match.start()].count("\n") + 1
            blocks.append((guide, line, info, match.group(2)))
    return blocks


def wrap(index: int, code: str) -> tuple[str, str]:
    imports = IMPORT.findall(code)
    body = IMPORT.sub("", code).strip("\n")
    all_imports = list(dict.fromkeys(PRELUDE_IMPORTS + imports))
    header = "\n".join(all_imports) + "\n\n"
    if TOP_LEVEL_TYPE.search(body):
        type_name = re.search(
            r"(?:class|interface|record|enum)\s+(\w+)", body
        ).group(1)
        # A public top-level type must live in a file of its own name;
        # guide fragments often reuse Main, so drop the modifier.
        body = re.sub(r"^public\s+(?=(?:final\s+|abstract\s+)?"
                      r"(?:class|interface|record|enum)\s)",
                      "", body, flags=re.MULTILINE)
        return f"Guide{index}_{type_name}.java", header + body + "\n"
    source = (
        header
        + f"final class Guide{index} {{\n"
        + PRELUDE_FIELDS
        + "    void run() throws Exception {\n"
        + body
        + "\n    }\n}\n"
    )
    return f"Guide{index}.java", source


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--classpath", required=True)
    args = parser.parse_args()

    blocks = extract_blocks()
    skipped = [b for b in blocks if "no-compile" in b[2]]
    compilable = [b for b in blocks if "no-compile" not in b[2]]
    print(
        f"{len(compilable)} Java guide blocks to compile, "
        f"{len(skipped)} marked no-compile"
    )
    for guide, line, _, _ in skipped:
        print(f"  no-compile: {guide}:{line}")

    failures = 0
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = pathlib.Path(tmp)
        for index, (guide, line, _, code) in enumerate(compilable):
            filename, source = wrap(index, code)
            source_path = tmp_path / filename
            source_path.write_text(source)
            result = subprocess.run(
                [
                    "javac", "-proc:none",
                    "-cp", args.classpath,
                    "-d", str(tmp_path / "out"),
                    str(source_path),
                ],
                capture_output=True,
                text=True,
            )
            if result.returncode != 0:
                failures += 1
                print(f"\nFAIL {guide}:{line}", file=sys.stderr)
                print(result.stderr, file=sys.stderr)
    if failures:
        print(f"{failures} Java guide block(s) do not compile",
              file=sys.stderr)
        return 1
    print("All Java guide blocks compile against the built SDK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
