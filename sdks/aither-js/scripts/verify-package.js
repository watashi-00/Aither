import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

const requiredFiles = [
  path.join("prebuilds", "linux-x64", "aither_napi.node"),
  path.join("prebuilds", "linux-x64", "libaither_shim.so"),
  path.join("prebuilds", "win32-x64", "aither_napi.node"),
  path.join("prebuilds", "win32-x64", "aither_shim.dll"),
  path.join("runtime", "src", "aither", "host", "bootstrap.lua"),
  "LICENSE",
  "LUA-LICENSE.txt"
];

const missing = requiredFiles.filter(
  (file) => !existsSync(path.join(packageRoot, file))
);
if (missing.length > 0) {
  console.error(
    "Refusing to pack an incomplete @aither-runtime/sdk-js package. "
      + "Missing staged assets:\n"
      + missing.map((file) => `  - ${file}`).join("\n")
      + "\nPrebuilds and bundled Runtime sources are staged by the release "
      + "workflow (scripts/prepare-package.js). Publish through CI or stage "
      + "the assets before packing."
  );
  process.exit(1);
}
