"""Tests for scripts/ci/sbom.py.

Run: python3 -m unittest scripts/ci/test_sbom.py
"""

import hashlib
import io
import json
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import sbom  # noqa: E402

POM = """<project xmlns="http://maven.apache.org/POM/4.0.0">
  <groupId>io.github.watashi-00</groupId>
  <artifactId>aither-sdk</artifactId>
  <version>1.0.0</version>
  <dependencies>
    <dependency>
      <groupId>org.jspecify</groupId>
      <artifactId>jspecify</artifactId>
      <version>1.0.0</version>
    </dependency>
    <dependency>
      <groupId>org.junit</groupId>
      <artifactId>junit</artifactId>
      <version>5.0.0</version>
      <scope>test</scope>
    </dependency>
  </dependencies>
</project>
"""


def make_tarball(path: Path) -> None:
    manifest = json.dumps(
        {"name": "@aither-runtime/sdk-js", "version": "1.0.0",
         "dependencies": {"left-pad": "1.0.0"}}
    ).encode()
    with tarfile.open(path, "w:gz") as tar:
        info = tarfile.TarInfo("package/package.json")
        info.size = len(manifest)
        tar.addfile(info, io.BytesIO(manifest))
        native = b"\x7fELF fixture"
        info = tarfile.TarInfo("package/prebuilds/linux-x64/aither.node")
        info.size = len(native)
        tar.addfile(info, io.BytesIO(native))


def make_jar(path: Path) -> None:
    with zipfile.ZipFile(path, "w") as jar:
        jar.writestr(
            "META-INF/maven/io.github.watashi-00/aither-sdk/pom.xml", POM
        )
        jar.writestr("native/linux-x86_64/libaither.so", b"\x7fELF fixture")


class SbomTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="aither-sbom-"))
        make_tarball(self.dir / "aither-runtime-sdk-js-1.0.0.tgz")
        make_jar(self.dir / "aither-sdk-1.0.0.jar")

    def test_generate_covers_artifacts_deps_and_natives(self):
        document = sbom.build_sbom(self.dir, "1.0.0", "a" * 40)
        self.assertEqual(sbom.validate_sbom(document), [])
        names = [c["name"] for c in document["components"]]
        self.assertIn("@aither-runtime/sdk-js", names)
        self.assertIn("aither-sdk", names)
        self.assertIn("left-pad", names)
        self.assertIn("org.jspecify:jspecify", names)
        self.assertNotIn("org.junit:junit", names)
        self.assertTrue(any(n.endswith(".node") for n in names))
        self.assertTrue(any(n.endswith(".so") for n in names))
        tarball = self.dir / "aither-runtime-sdk-js-1.0.0.tgz"
        digest = hashlib.sha256(tarball.read_bytes()).hexdigest()
        self.assertTrue(
            any(c["hashes"][0]["content"] == digest
                for c in document["components"] if c.get("hashes"))
        )

    def test_deterministic(self):
        first = sbom.build_sbom(self.dir, "1.0.0", "a" * 40)
        second = sbom.build_sbom(self.dir, "1.0.0", "a" * 40)
        self.assertEqual(first, second)

    def test_empty_directory_rejected(self):
        empty = Path(tempfile.mkdtemp(prefix="aither-sbom-empty-"))
        with self.assertRaises(ValueError):
            sbom.build_sbom(empty, "1.0.0", "a" * 40)

    def test_validate_rejects_garbage(self):
        self.assertTrue(sbom.validate_sbom({"bomFormat": "nope"}))


if __name__ == "__main__":
    unittest.main()
