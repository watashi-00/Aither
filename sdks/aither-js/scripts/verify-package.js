import { existsSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const packageRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);

const platformFiles = {
  "win32-x64": [
    "aither_napi.node",
    "aither_shim.dll",
    "lua55.dll",
    path.join("lua", "aither", "transport", "_native.dll"),
    path.join("lua", "aither", "fs", "_native.dll"),
    "OPENSSL-LICENSE.txt",
  ],
  "linux-x64": [
    "aither_napi.node",
    "libaither_shim.so",
    "liblua5.5.so.0",
    "libssl.so.3",
    "libcrypto.so.3",
    path.join("lua", "aither", "transport", "_native.so"),
    path.join("lua", "aither", "fs", "_native.so"),
    "OPENSSL-LICENSE.txt",
  ],
  "linux-arm64": [
    "aither_napi.node",
    "libaither_shim.so",
    "liblua5.5.so.0",
    "libssl.so.3",
    "libcrypto.so.3",
    path.join("lua", "aither", "transport", "_native.so"),
    path.join("lua", "aither", "fs", "_native.so"),
    "OPENSSL-LICENSE.txt",
  ],
  "darwin-arm64": [
    "aither_napi.node",
    "libaither_shim.dylib",
    "liblua5.5.dylib",
    "libssl.3.dylib",
    "libcrypto.3.dylib",
    path.join("lua", "aither", "transport", "_native.so"),
    path.join("lua", "aither", "fs", "_native.so"),
    "OPENSSL-LICENSE.txt",
  ],
};

function verifyMainPackage() {
  const requiredFiles = [
    "package.json",
    path.join("bridge", "napi", "index.js"),
    path.join("sdk-js", "index.js"),
    path.join("sdk-ts", "index.d.ts"),
    path.join("runtime", "src", "aither", "host", "bootstrap.lua"),
    "LICENSE",
    "LUA-LICENSE.txt",
  ];

  const missing = requiredFiles.filter(
    (file) => !existsSync(path.join(packageRoot, file)),
  );

  if (missing.length > 0) {
    fail(
      "@aither-runtime/sdk-js",
      missing,
      "Run scripts/prepare-package.js before packing.",
    );
  }

  console.error("Verified @aither-runtime/sdk-js.");
}

function verifyPlatformPackage(platform) {
  const platformRoot = path.join(packageRoot, "platforms", platform);
  const prebuildRoot = path.join(platformRoot, "prebuilds");

  const requiredFiles = [
    "package.json",
    "README.md",
    "LICENSE",
    "LUA-LICENSE.txt",
    ...platformFiles[platform].map((file) => path.join("prebuilds", file)),
  ];

  const missing = requiredFiles.filter(
    (file) => !existsSync(path.join(platformRoot, file)),
  );

  if (platform === "win32-x64") {
    const files = existsSync(prebuildRoot) ? readdirSync(prebuildRoot) : [];

    if (!files.some((file) => /^libssl.*\.dll$/i.test(file))) {
      missing.push(path.join("prebuilds", "libssl*.dll"));
    }

    if (!files.some((file) => /^libcrypto.*\.dll$/i.test(file))) {
      missing.push(path.join("prebuilds", "libcrypto*.dll"));
    }
  }

  if (missing.length > 0) {
    fail(`@aither-runtime/sdk-js-${platform}`, missing);
  }

  console.error(`Verified @aither-runtime/sdk-js-${platform}.`);
}

function fail(
  packageName,
  missing,
  instruction = "Stage the required assets before packing.",
) {
  console.error(
    `Refusing to pack an incomplete ${packageName} package. ` +
      "Missing assets:\n" +
      missing.map((file) => `  - ${file}`).join("\n") +
      `\n${instruction}`,
  );

  process.exit(1);
}

const requestedPlatform = process.argv[2];

if (!requestedPlatform) {
  verifyMainPackage();
} else if (Object.hasOwn(platformFiles, requestedPlatform)) {
  verifyPlatformPackage(requestedPlatform);
} else {
  console.error(
    `Unknown platform "${requestedPlatform}". ` +
      `Supported platforms: ${Object.keys(platformFiles).join(", ")}.`,
  );

  process.exit(1);
}
