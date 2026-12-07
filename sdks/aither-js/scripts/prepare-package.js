import {
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  rmSync
} from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repositoryRoot = path.resolve(packageRoot, "../..");
const prebuildRoot = path.join(packageRoot, "prebuilds");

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

for (const [platform, files] of Object.entries(platformFiles)) {
  const platformRoot = path.join(prebuildRoot, platform);
  for (const file of files) {
    const filePath = path.join(platformRoot, file);
    if (!existsSync(filePath)) {
      throw new Error(`Missing ${platform} runtime asset: ${filePath}`);
    }
  }
  if (platform === "win32-x64") {
    const filesInPlatformRoot = readdirSync(platformRoot);
    if (!filesInPlatformRoot.some((file) => /^libssl.*\.dll$/i.test(file))) {
      throw new Error(`Missing Windows OpenSSL SSL DLL in ${platformRoot}`);
    }
    if (!filesInPlatformRoot.some((file) => /^libcrypto.*\.dll$/i.test(file))) {
      throw new Error(`Missing Windows OpenSSL Crypto DLL in ${platformRoot}`);
    }
  }
}

const stagedRuntime = path.join(packageRoot, "runtime");
rmSync(stagedRuntime, { recursive: true, force: true });
mkdirSync(stagedRuntime, { recursive: true });
cpSync(path.join(repositoryRoot, "src"), path.join(stagedRuntime, "src"), {
  recursive: true
});
copyFileSync(path.join(repositoryRoot, "LICENSE"), path.join(packageRoot, "LICENSE"));
copyFileSync(
  path.join(repositoryRoot, "LUA-LICENSE.txt"),
  path.join(packageRoot, "LUA-LICENSE.txt")
);
