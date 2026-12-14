import { existsSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

// Mirror of the required assets in scripts/prepare-package.js. Keep both
// lists in sync: anything prepare-package.js requires before staging must
// also be required here before packing.
const platformFiles = {
  "win32-x64": [
    "aither_napi.node",
    "aither_shim.dll",
    "lua55.dll",
    path.join("lua", "aither", "transport", "_native.dll"),
    path.join("lua", "aither", "fs", "_native.dll"),
    "OPENSSL-LICENSE.txt"
  ],
  "linux-x64": [
    "aither_napi.node",
    "libaither_shim.so",
    "liblua5.5.so.0",
    "libssl.so.3",
    "libcrypto.so.3",
    path.join("lua", "aither", "transport", "_native.so"),
    path.join("lua", "aither", "fs", "_native.so"),
    "OPENSSL-LICENSE.txt"
  ]
};

const requiredFiles = [
  ...Object.entries(platformFiles).flatMap(([platform, files]) =>
    files.map((file) => path.join("prebuilds", platform, file))
  ),
  path.join("runtime", "src", "aither", "host", "bootstrap.lua"),
  "LICENSE",
  "LUA-LICENSE.txt"
];

const missing = requiredFiles.filter(
  (file) => !existsSync(path.join(packageRoot, file))
);

// Windows OpenSSL DLL names carry version suffixes (libssl-3-x64.dll), so
// they are matched by pattern exactly like prepare-package.js does.
const win32Root = path.join(packageRoot, "prebuilds", "win32-x64");
const win32Files = existsSync(win32Root) ? readdirSync(win32Root) : [];
if (!win32Files.some((file) => /^libssl.*\.dll$/i.test(file))) {
  missing.push(path.join("prebuilds", "win32-x64", "libssl*.dll"));
}
if (!win32Files.some((file) => /^libcrypto.*\.dll$/i.test(file))) {
  missing.push(path.join("prebuilds", "win32-x64", "libcrypto*.dll"));
}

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
