import {
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  rmSync,
} from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const packageRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
);
const repositoryRoot = path.resolve(packageRoot, "../..");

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

// Platforms to validate and stage, defaulting to every published
// platform. Pull request packaging validation passes the subset it
// built, since macOS prebuilds only exist on release and manual runs.
const requestedPlatforms =
  process.argv.length > 2 ? process.argv.slice(2) : Object.keys(platformFiles);
for (const platform of requestedPlatforms) {
  if (!Object.hasOwn(platformFiles, platform)) {
    throw new Error(`Unknown platform: ${platform}`);
  }
}

// Validate platform runtime assets.
for (const platform of requestedPlatforms) {
  const files = platformFiles[platform];
  const platformRoot = path.join(packageRoot, "platforms", platform);
  const prebuildRoot = path.join(platformRoot, "prebuilds");

  for (const file of files) {
    const filePath = path.join(prebuildRoot, file);

    if (!existsSync(filePath)) {
      throw new Error(`Missing ${platform} runtime asset: ${filePath}`);
    }
  }

  if (platform === "win32-x64") {
    const filesInPrebuildRoot = readdirSync(prebuildRoot);

    if (!filesInPrebuildRoot.some((file) => /^libssl.*\.dll$/i.test(file))) {
      throw new Error(`Missing Windows OpenSSL SSL DLL in ${prebuildRoot}`);
    }

    if (!filesInPrebuildRoot.some((file) => /^libcrypto.*\.dll$/i.test(file))) {
      throw new Error(`Missing Windows OpenSSL Crypto DLL in ${prebuildRoot}`);
    }
  }
}

// Stage documentation and license files in each platform package.
for (const platform of requestedPlatforms) {
  const platformRoot = path.join(packageRoot, "platforms", platform);

  copyFileSync(
    path.join(packageRoot, "README.md"),
    path.join(platformRoot, "README.md"),
  );

  copyFileSync(
    path.join(repositoryRoot, "LICENSE"),
    path.join(platformRoot, "LICENSE"),
  );

  // The platform tarball ships the Lua binaries, so it carries the
  // Lua license itself instead of relying on the main package.
  copyFileSync(
    path.join(repositoryRoot, "LUA-LICENSE.txt"),
    path.join(platformRoot, "LUA-LICENSE.txt"),
  );
}

// Stage Lua runtime sources in the main SDK package.
const stagedRuntime = path.join(packageRoot, "runtime");

rmSync(stagedRuntime, { recursive: true, force: true });
mkdirSync(stagedRuntime, { recursive: true });

cpSync(path.join(repositoryRoot, "src"), path.join(stagedRuntime, "src"), {
  recursive: true,
});

// Stage main SDK license files.
copyFileSync(
  path.join(repositoryRoot, "LICENSE"),
  path.join(packageRoot, "LICENSE"),
);

copyFileSync(
  path.join(repositoryRoot, "LUA-LICENSE.txt"),
  path.join(packageRoot, "LUA-LICENSE.txt"),
);

console.log(
  "Prepared the main JavaScript SDK package and validated platform assets.",
);
